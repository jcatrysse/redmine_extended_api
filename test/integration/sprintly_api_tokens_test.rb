# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

# SPR-4696: personal API tokens end to end — issuing them over the API, then signing requests in
# with them through redmine_openid_connect, which hands `Bearer sprt_pat_…` to Sprintly::ApiTokens.
#
# Fixtures used: jsmith (2) is a member of projects 1 (ecookbook), 2 (onlinestore) and 5;
# dlopper (3) of project 1 only; `admin` (1) is the Redmine administrator, outside the role model.
class SprintlyApiTokensTest < Redmine::ApiTest::Base
  Permissions = RedmineExtendedApi::Sprintly::Permissions
  Store = RedmineExtendedApi::Sprintly::Store

  DEV = %w[issues.view issues.create issues.edit issues.add_notes wiki.view projects.view projects.create
           sections.issues issues.change_status api.tokens].freeze
  VIEWER = %w[issues.view wiki.view projects.view].freeze
  PASSWORDS = { 'dlopper' => 'foo' }.freeze

  def setup
    super
    skip 'needs redmine_openid_connect, which signs tokens in' unless defined?(RedmineOpenidConnect::ApplicationControllerPatch)
    skip 'needs Redmine 7 (User#oauth_scope)' unless User.method_defined?(:oauth_scope=)
    Store.clear!
    post '/sprintly/import.json', params: { import: {
      roles: [
        { key: 'developer', name: 'Developer', permissions: DEV, preset: 'developer' },
        { key: 'viewer', name: 'Viewer', permissions: VIEWER, preset: 'viewer' }
      ],
      users: { '2' => ['developer'], '3' => ['viewer'] }, groups: {}, default_role: 'viewer', projects: {}
    } }.to_json, headers: json_headers('admin')
    assert_response :success
  end

  def json_headers(login)
    credentials(login, PASSWORDS[login]).merge('CONTENT_TYPE' => 'application/json')
  end

  def bearer(token)
    { 'HTTP_AUTHORIZATION' => "Bearer #{token}" }
  end

  def issue_token(login = 'jsmith', **attrs)
    body = { name: 'CI', scopes: %w[issues.view], project_ids: nil, expires_on: (Date.current + 30).iso8601 }.merge(attrs)
    post '/sprintly/api_tokens.json', params: { api_token: body }.to_json, headers: json_headers(login)
    JSON.parse(response.body)
  end

  def created_token(login = 'jsmith', **attrs)
    body = issue_token(login, **attrs)
    assert_response :created, body.inspect
    body['api_token']['token']
  end

  def developer
    Role.givable.find_by!(name: 'Developer')
  end

  # ---- issuing ------------------------------------------------------------------------

  test 'creating needs api.tokens' do
    body = issue_token('dlopper')
    assert_response :forbidden
    assert_match(/not allowed/, body['errors'].first)
  end

  test 'the token is shown once, then only its prefix' do
    body = issue_token
    assert_response :created
    token = body['api_token']['token']
    assert_match(/\Asprt_pat_[A-Za-z0-9]{40}\z/, token)
    assert_equal token[0, 13], body['api_token']['token_prefix']

    get '/sprintly/api_tokens.json', headers: credentials('jsmith')
    assert_response :success
    listed = JSON.parse(response.body)['api_tokens']
    assert_equal [body['api_token']['id']], listed.map { |t| t['id'] }
    assert_nil listed.first['token']
    refute SprintlyApiToken.where(token_digest: token).exists?, 'only a digest is stored'
  end

  test 'a token gets no permission its user does not hold, and no project they are not in' do
    body = issue_token(scopes: %w[issues.view wiki.delete admin.users api.tokens nonsense.id])
    assert_response :unprocessable_entity
    assert_match(/wiki\.delete/, body['errors'].join)
    assert_match(/admin\.users/, body['errors'].join)
    assert_match(/api\.tokens/, body['errors'].join)

    body = issue_token(project_ids: [1, 3])
    assert_response :unprocessable_entity
    assert_match(/not a member of: 3/, body['errors'].join)
  end

  test 'an expiry date is between tomorrow and a year away' do
    ['soon', Date.current.iso8601, (Date.current + 366).iso8601].each do |date|
      issue_token(expires_on: date)
      assert_response :unprocessable_entity, date.inspect
    end
    issue_token(expires_on: (Date.current + 365).iso8601)
    assert_response :created
  end

  test 'a token may be made never to expire' do
    body = issue_token(expires_on: nil)
    assert_response :created
    assert_nil body['api_token']['expires_on']
    assert_equal false, body['api_token']['expired']
    assert_nil SprintlyApiToken.last.expires_on

    travel_to(Date.current + 2000) do
      get '/sprintly/me.json', headers: bearer(body['api_token']['token'])
      assert_response :success
    end
  end

  test 'an administrator token cannot be limited to projects' do
    body = issue_token('admin', scopes: %w[admin.access issues.view], project_ids: [2])
    assert_response :unprocessable_entity
    assert_match(/administrator token/, body['errors'].join)
  end

  # ---- signing in -----------------------------------------------------------------------

  test 'a token signs API requests in without asking Keycloak' do
    token = created_token
    ApplicationController.any_instance.expects(:find_user_by_oidc_token).never

    get '/issues.json', headers: bearer(token)
    assert_response :success
    assert_operator JSON.parse(response.body)['total_count'], :>, 0
    assert SprintlyApiToken.last.last_used_on.present?
  end

  test 'it may do only what both the token and the user may' do
    token = created_token(scopes: %w[issues.view])

    get '/projects/ecookbook/wiki/CookBook_documentation.json', headers: bearer(token)
    assert_response :forbidden, 'wiki.view is the user\'s but was not given to the token'

    post '/issues.json', params: { issue: { project_id: 1, subject: 'From a token', tracker_id: 1 } }.to_json,
                         headers: bearer(token).merge('CONTENT_TYPE' => 'application/json')
    assert_response :forbidden, 'issues.create is the user\'s but was not given to the token'
  end

  test 'taking a permission from the user takes it from their tokens at once' do
    token = created_token(scopes: %w[issues.view])
    get '/issues/1.json', headers: bearer(token)
    assert_response :success

    put "/sprintly/roles/#{developer.id}.json",
        params: { role: { name: 'Developer', permissions: DEV - %w[issues.view] } }.to_json, headers: json_headers('admin')
    assert_response :success

    get '/issues/1.json', headers: bearer(token)
    assert_response :forbidden
  end

  # Redmine 7.0.2 (the tenant image) applies the OAuth scope in User#allowed_to? only: its
  # visibility queries ignore it and it has no `oauth_scope` reader. Lists must still obey the token.
  test 'a token without issues.view lists no issues, whatever else it may do to them' do
    [created_token(scopes: %w[issues.change_status], project_ids: [1]), created_token(scopes: %w[issues.change_status])].each do |token|
      get '/issues.json?status_id=*', headers: bearer(token)
      assert_response :forbidden

      get '/projects/ecookbook/issues.json?status_id=*', headers: bearer(token)
      assert_response :forbidden

      get '/issues/1.json', headers: bearer(token)
      assert_response :forbidden
    end
  end

  test 'a list is narrowed to the token even where the request itself is allowed' do
    token = created_token(scopes: %w[issues.view])
    assert_equal [], Issue.visible(User.find(2).tap { |u| u.oauth_scope = [:view_project] }).to_a,
                 'a user under a scope without view_issues sees no issue'
    get '/issues.json?status_id=*', headers: bearer(token)
    assert_response :success
    assert_operator JSON.parse(response.body)['total_count'], :>, 0
  end

  test 'a token limited to projects sees nothing of the others' do
    token = created_token(scopes: %w[issues.view projects.view], project_ids: [1])

    get '/issues.json?status_id=*&limit=100', headers: bearer(token)
    assert_response :success
    assert_equal [1], JSON.parse(response.body)['issues'].map { |i| i['project']['id'] }.uniq

    get '/issues/4.json', headers: bearer(token)
    assert_response :forbidden, 'issue 4 is in onlinestore, which jsmith may see but the token may not'

    get '/projects.json', headers: bearer(token)
    assert_equal [1], JSON.parse(response.body)['projects'].map { |p| p['id'] }
  end

  test 'creating projects needs projects.create on the token and no project limit' do
    body = { project: { name: 'Made by a token', identifier: 'made-by-a-token' } }.to_json
    headers = ->(t) { bearer(t).merge('CONTENT_TYPE' => 'application/json') }

    post '/projects.json', params: body, headers: headers.call(created_token(scopes: %w[issues.view]))
    assert_response :forbidden

    post '/projects.json', params: body, headers: headers.call(created_token(scopes: %w[projects.create], project_ids: [1]))
    assert_response :forbidden

    post '/projects.json', params: body, headers: headers.call(created_token(scopes: %w[projects.create]))
    assert_response :created
  end

  test 'an administrator acts as one only with admin.access on the token' do
    get '/users.json', headers: bearer(created_token('admin', scopes: %w[issues.view]))
    assert_response :forbidden

    get '/users.json', headers: bearer(created_token('admin', scopes: %w[admin.access]))
    assert_response :success
  end

  test 'me answers what the token may do' do
    token = created_token(scopes: %w[issues.view wiki.view], project_ids: [2])
    get '/sprintly/me.json', headers: bearer(token)
    assert_response :success
    me = JSON.parse(response.body)['me']
    assert_equal({ 'id' => SprintlyApiToken.last.id, 'scopes' => %w[issues.view wiki.view], 'project_ids' => [2] }, me['api_token'])
    assert_equal ['2'], me['projects'].keys
    assert_equal %w[issues.view wiki.view].sort, me['projects']['2']['permissions'].sort
    assert_empty me['global']['permissions'] - %w[issues.view wiki.view]
  end

  test 'revoked, expired, unknown tokens and locked users sign nobody in' do
    revoked = created_token
    delete "/sprintly/api_tokens/#{SprintlyApiToken.last.id}.json", headers: credentials('jsmith')
    assert_response :no_content

    expired = created_token
    SprintlyApiToken.last.update_columns(expires_on: Date.current - 1)

    locked = created_token
    # /sprintly/me needs a signed-in user; a refused token leaves the request anonymous.
    [revoked, expired, "#{SprintlyApiToken::PREFIX}#{'x' * 40}"].each do |token|
      get '/sprintly/me.json', headers: bearer(token)
      assert_response :unauthorized, token
    end

    get '/sprintly/me.json', headers: bearer(locked)
    assert_response :success
    User.find(2).lock!
    get '/sprintly/me.json', headers: bearer(locked)
    assert_response :unauthorized
  end

  test 'a token cannot manage tokens' do
    token = created_token
    get '/sprintly/api_tokens.json', headers: bearer(token)
    assert_response :forbidden
    post '/sprintly/api_tokens.json', params: { api_token: { name: 'x' } }.to_json,
                                      headers: bearer(token).merge('CONTENT_TYPE' => 'application/json')
    assert_response :forbidden
  end

  test 'a token does not sign in the HTML pages' do
    token = created_token
    get '/my/account', headers: bearer(token)
    assert_redirected_to %r{/login}
  end

  test 'the migration runs again on a database that has the table' do
    require File.expand_path('../../db/migrate/20261130120000_create_sprintly_api_tokens', __dir__)
    token = created_token
    ActiveRecord::Migration.suppress_messages { CreateSprintlyApiTokens.new.migrate(:up) }
    get '/sprintly/me.json', headers: bearer(token)
    assert_response :success
  end

  test 'revoking is for the owner and administrators; the admin sees everyone\'s' do
    created_token
    id = SprintlyApiToken.last.id
    put "/sprintly/roles/#{Role.givable.find_by!(name: 'Viewer').id}.json",
        params: { role: { name: 'Viewer', permissions: VIEWER + %w[api.tokens] } }.to_json, headers: json_headers('admin')
    delete "/sprintly/api_tokens/#{id}.json", headers: credentials('dlopper', 'foo')
    assert_response :not_found

    get '/sprintly/api_tokens.json?all=1', headers: credentials('admin')
    listed = JSON.parse(response.body)['api_tokens']
    assert_equal({ 'id' => 2, 'name' => User.find(2).name }, listed.first['user'])

    delete "/sprintly/api_tokens/#{id}.json", headers: credentials('admin')
    assert_response :no_content
    assert SprintlyApiToken.find(id).revoked?
  end
end
