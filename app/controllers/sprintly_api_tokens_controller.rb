# frozen_string_literal: true

# SPR-4696: the signed-in user's personal API tokens (Sprintly::ApiTokens).
#
#   GET    /sprintly/api_tokens.json          → { "api_tokens": [token] }, own, not revoked, newest first;
#                                               `?all=1` for an administrator: everyone's, with `user`
#   POST   /sprintly/api_tokens.json          { "api_token": { "name", "scopes": [], "project_ids": [] | null,
#                                               "expires_on": "YYYY-MM-DD" | null } } — null: never expires
#                                             → 201 { "api_token": token + "token" } — the only time the
#                                               token itself is shown; 422 { "errors": [] }
#   DELETE /sprintly/api_tokens/:id.json      → 204; own, or anyone's for an administrator
#
# Creating needs `api.tokens` (or the admin flag); listing and revoking your own does not, so a
# user who lost the permission can still see and revoke what they made. None of it is open to a
# request signed in by a token: a leaked token must not be able to mint or extend tokens.
# Also reachable through the proxy as /extended_api/sprintly/... .
class SprintlyApiTokensController < ApplicationController
  ApiTokens = RedmineExtendedApi::Sprintly::ApiTokens

  accept_api_auth :index, :create, :destroy

  before_action :require_login
  before_action :refuse_token_requests
  before_action :require_issuer, only: :create

  def index
    all = params[:all].to_s == '1' && User.current.admin?
    tokens = SprintlyApiToken.active.order(created_on: :desc, id: :desc)
    tokens = all ? tokens.preload(:user) : tokens.where(user_id: User.current.id)
    render json: { api_tokens: tokens.map { |token| token.as_payload(with_user: all) } }
  end

  def create
    attrs = params.require(:api_token).permit(:name, :expires_on, :project_ids, scopes: [], project_ids: []).to_h.symbolize_keys
    # `project_ids: null` means every project; JSON null does not survive `permit` as a key.
    attrs[:project_ids] = nil unless params[:api_token].key?(:project_ids) && !params[:api_token][:project_ids].nil?
    attrs[:expires_on] = nil if params[:api_token][:expires_on].nil?
    token = ApiTokens.build(User.current, attrs)
    token.save!
    render json: { api_token: token.as_payload }, status: :created
  rescue ApiTokens::InvalidError => e
    render json: { errors: e.errors }, status: :unprocessable_entity
  rescue ActionController::ParameterMissing
    render json: { errors: ['api_token missing'] }, status: :unprocessable_entity
  end

  def destroy
    token = SprintlyApiToken.active.find_by(id: params[:id])
    return render_404 unless token && (token.user_id == User.current.id || User.current.admin?)

    token.revoke!
    head :no_content
  end

  private

  def refuse_token_requests
    return unless User.current.try(:sprintly_api_token)

    render json: { errors: ['API tokens cannot be managed with an API token'] }, status: :forbidden
  end

  def require_issuer
    return if ApiTokens.may_issue?(User.current)

    render json: { errors: ['You are not allowed to create API tokens'] }, status: :forbidden
  end
end
