# Tests of the HTTP endpoints. No network: RestClient is stubbed.
#
#   bundle exec ruby test/authenticator_test.rb

require 'minitest/autorun'
require 'json'
require 'jwt'
require 'rack/mock_request'
require 'rest-client'
require 'sinatra/base'
require 'tempfile'
require 'uri'
require 'yaml'

module TestIdp
  EC = Hash.new { |keys, name| keys[name] = OpenSSL::PKey::EC.generate('prime256v1') }
  RSA = OpenSSL::PKey::RSA.new(2048)
  FOREIGN_RSA = OpenSSL::PKey::RSA.new(2048)
  KID = 'test-key'

  CERT = OpenSSL::X509::Certificate.new.tap do |cert|
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=test')
    cert.public_key = RSA.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    cert.sign(RSA, OpenSSL::Digest.new('SHA256'))
  end

  CONFIG = {
    'external_base_url' => 'https://leihs.example.org',
    'name' => 'example',
    'tenant' => 'tenant-id',
    'client_id' => 'client-id',
    'email_attribute' => 'upn',
    'private_key' => EC[:service].to_pem,
    'public_key' => EC[:service].public_to_pem,
    'leihs_public_key' => EC[:leihs].public_to_pem
  }.freeze

  class << self
    attr_accessor :requests, :token_response
  end

  def self.get(url)
    requests << url
    case url
    when %r{/\.well-known/openid-configuration\z}
      { jwks_uri: 'https://idp.example.org/keys',
        end_session_endpoint: 'https://idp.example.org/logout' }.to_json
    when 'https://idp.example.org/keys'
      { keys: [{ kid: KID, x5c: [[CERT.to_der].pack('m0')] }] }.to_json
    else raise "unexpected GET #{url}"
    end
  end

  def self.post(url, params)
    requests << [url, params]
    token_response.to_json
  end
end

RestClient.define_singleton_method(:get) { |url, *| TestIdp.get(url) }
RestClient.define_singleton_method(:post) { |url, params, *| TestIdp.post(url, params) }

# the script starts the server on its last line
Sinatra::Base.define_singleton_method(:run!) { |*| nil }

Tempfile.create('config') do |file|
  file.write(TestIdp::CONFIG.to_yaml)
  file.flush
  ARGV.replace(['-c', file.path, '-l', 'fatal'])
  load File.expand_path('../aad-leihs-authenticator', __dir__)
end

class AuthenticatorTest < Minitest::Test
  PREFIX = '/authenticators/ms-open-id/example'

  def setup
    TestIdp.requests = []
    TestIdp.token_response = nil
    start
  end

  def start(extra = {})
    $config = TestIdp::CONFIG.merge(send_login_hint: true).merge(extra).with_indifferent_access
    @app = Rack::MockRequest.new(AuthenticatorApp.new)
  end

  def query(response)
    URI.decode_www_form(URI(response['Location']).query).to_h
  end

  def leihs_token(claims = {})
    payload = { email: 'User@example.org', server_base_url: 'https://leihs.example.org',
                path: '/sign-in/external-authentication/example/sign-in',
                exp: Time.now.to_i + 60 }.merge(claims)
    JWT.encode(payload, TestIdp::EC[:leihs], 'ES256')
  end

  def id_token(claims, key: TestIdp::RSA)
    JWT.encode({ upn: 'user@example.org' }.merge(claims), key, 'RS256', { kid: TestIdp::KID })
  end

  def sign_in(token = leihs_token)
    @app.get("#{PREFIX}/sign-in?#{URI.encode_www_form(token: token)}")
  end

  def callback(params)
    @app.post("#{PREFIX}/callback", params: params,
              'HTTP_ORIGIN' => 'https://login.microsoftonline.com')
  end

  def assert_signed_in(response)
    assert_equal 303, response.status
    assert response['Location'].start_with?(
      'https://leihs.example.org/sign-in/external-authentication/example/sign-in?token=')
    payload, = JWT.decode(query(response)['token'], TestIdp::EC[:service], true, algorithm: 'ES256')
    assert_equal true, payload['success']
    assert_equal 'user@example.org', payload['email']
    assert_equal 'session-1', payload['external_session_id']
  end

  def test_status
    response = @app.get("#{PREFIX}/status")
    assert_equal [200, 'OK'], [response.status, response.body]
  end

  def test_info_is_closed_in_production
    refute_includes @app.get("#{PREFIX}/info").body, 'Environment Variables'
  end

  def test_implicit_flow
    assert_includes TestIdp.requests,
      'https://login.microsoftonline.com/tenant-id/.well-known/openid-configuration'
    params = query(sign_in)
    assert_equal 'id_token', params['response_type']
    assert_equal 'User@example.org', params['login_hint']
    assert_equal "https://leihs.example.org#{PREFIX}/callback", params['redirect_uri']
    assert_signed_in callback(state: params['state'], session_state: 'session-1',
                              id_token: id_token({ nonce: params['nonce'] }))
  end

  def test_code_flow_with_client_secret
    start('client_secret' => 'secret')
    params = query(sign_in)
    assert_equal %w[code S256], params.values_at('response_type', 'code_challenge_method')
    TestIdp.token_response = { id_token: id_token({ nonce: params['nonce'] }) }
    assert_signed_in callback(state: params['state'], session_state: 'session-1', code: 'code-1')
    url, body = TestIdp.requests.last
    assert_equal 'https://login.microsoftonline.com/tenant-id/oauth2/v2.0/token', url
    assert_equal %w[code-1 secret], body.values_at(:code, :client_secret)
    challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(body[:code_verifier]), padding: false)
    assert_equal params['code_challenge'], challenge
  end

  def test_login_hint_can_be_disabled
    start('send_login_hint' => false)
    refute query(sign_in).key?('login_hint')
  end

  def test_nonce_works_once
    params = query(sign_in)
    form = { state: params['state'], session_state: 'session-1',
             id_token: id_token({ nonce: params['nonce'] }) }
    assert_signed_in callback(form)
    assert_equal 403, callback(form).status
  end

  def test_other_account_is_refused
    params = query(sign_in)
    response = callback(state: params['state'],
                        id_token: id_token({ nonce: params['nonce'], upn: 'other@example.org' }))
    assert_equal 403, response.status
    assert_includes response.body, 'account mismatch'
  end

  def test_id_token_with_foreign_signature_is_refused
    params = query(sign_in)
    response = callback(state: params['state'],
                        id_token: id_token({ nonce: params['nonce'] }, key: TestIdp::FOREIGN_RSA))
    assert_equal 500, response.status
    assert_nil response['Location']
  end

  def test_state_with_foreign_signature_is_refused
    state = JWT.encode({ sign_in_request_token: leihs_token }, TestIdp::EC[:foreign], 'ES256')
    response = callback(state: state, id_token: id_token({ nonce: query(sign_in)['nonce'] }))
    assert_equal 500, response.status
    assert_nil response['Location']
  end

  def test_expired_sign_in_request
    response = sign_in(leihs_token(exp: Time.now.to_i - 60))
    assert_equal 403, response.status
    assert_includes response.body, 'Token Expired'
  end

  def assert_refused(response)
    assert_equal 403, response.status
    assert_nil response['Location']
    assert_includes response.body, 'return address'
  end

  FOREIGN_ADDRESSES = [
    { server_base_url: 'https://other.example.org' },
    { server_base_url: 'http://leihs.example.org' },
    { server_base_url: 'https://leihs.example.org:8443' },
    { server_base_url: 'https://leihs.example.org.other.example' },
    { server_base_url: 'https://user@leihs.example.org' },
    { server_base_url: '//leihs.example.org' },
    { server_base_url: 'javascript:alert(1)' },
    { server_base_url: '' },
    { server_base_url: nil },
    { path: '.other.example/' },
    { path: '@other.example/' }
  ].freeze

  def test_foreign_return_address_is_refused
    FOREIGN_ADDRESSES.each { |claims| assert_refused sign_in(leihs_token(claims)) }
  end

  def test_foreign_return_address_is_refused_after_the_provider
    nonce = query(sign_in)['nonce']
    token = leihs_token(server_base_url: 'https://other.example.org')
    state = JWT.encode({ sign_in_request_token: token }, TestIdp::EC[:service], 'ES256')
    assert_refused callback(state: state, id_token: id_token({ nonce: nonce }))
  end

  def test_allowed_base_urls
    start('allowed_base_urls' => ['https://lending.example.org', 'https://LEIHS.example.org:443/'])
    %w[https://lending.example.org https://leihs.example.org].each do |url|
      assert_equal 302, sign_in(leihs_token(server_base_url: url)).status
    end
    assert_refused sign_in(leihs_token(server_base_url: 'https://other.example.org'))
    start('allowed_base_urls' => ['https://lending.example.org'])
    assert_refused sign_in
  end

  def test_expired_sign_in_request_links_to_an_allowed_address
    { 'https://leihs.example.org' => 'https://leihs.example.org',
      'https://other.example.org' => 'https://leihs.example.org',
      '"><script>' => 'https://leihs.example.org' }.each do |url, link|
      response = sign_in(leihs_token(exp: Time.now.to_i - 60, server_base_url: url))
      assert_includes response.body, %(<a href="#{link}">)
    end
  end

  def test_sign_in_request_with_foreign_signature_is_refused
    response = sign_in(JWT.encode({ email: 'user@example.org' }, TestIdp::EC[:foreign], 'ES256'))
    assert_equal 500, response.status
    assert_nil response['Location']
  end

  def test_sign_out
    token = leihs_token(back_to: 'https://leihs.example.org/')
    response = @app.get("#{PREFIX}/sign-out?#{URI.encode_www_form(token: token)}")
    assert_equal 'https://idp.example.org/logout?post_logout_redirect_uri=https%3A%2F%2Fleihs.example.org%2F',
      response['Location']
  end

  def test_single_sign_out
    response = @app.get("#{PREFIX}/sso-sign-out?sid=session-1")
    assert response['Location'].start_with?(
      'https://leihs.example.org/sign-out/external-authentication/example/sso-sign-out?token=')
    payload, = JWT.decode(query(response)['token'], TestIdp::EC[:service], true, algorithm: 'ES256')
    assert_equal 'session-1', payload['external_session_id']
  end
end
