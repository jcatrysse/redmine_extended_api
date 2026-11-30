# frozen_string_literal: true

# SPR-4696: one personal API token of one user. See Sprintly::ApiTokens for how a request is
# authenticated with it and what it may do.
#
# `scopes` are Sprintly permission ids (`issues.view`, ...); `project_ids` is nil for every
# project the user is in, or the projects the token is limited to. Neither ever widens what the
# user may do: they are intersected with the user's live roles on every request.
class SprintlyApiToken < ApplicationRecord
  PREFIX = 'sprt_pat_'
  NAME_MAX = 60
  MAX_DAYS = 365
  # How much of the token is kept in clear, to tell tokens apart in a list.
  SHOWN_LENGTH = PREFIX.length + 4
  LAST_USED_GRANULARITY = 60

  belongs_to :user

  serialize :scopes, coder: JSON
  serialize :project_ids, coder: JSON

  validates :name, presence: true, length: { maximum: NAME_MAX }
  validates :token_digest, presence: true, uniqueness: true

  before_create { self.created_on ||= Time.now }

  scope :active, -> { where(revoked_on: nil) }
  # `expires_on` nil: the token does not expire.
  scope :usable, -> { active.where('expires_on IS NULL OR expires_on >= ?', Date.current) }

  attr_reader :token

  def self.digest(token)
    Digest::SHA256.hexdigest(token.to_s)
  end

  # A new token for `user`; the clear token is readable from #token until the record is saved
  # and then never again.
  def self.issue(user:, name:, scopes:, project_ids:, expires_on:)
    token = "#{PREFIX}#{SecureRandom.alphanumeric(40)}"
    record = new(user: user, name: name.to_s.strip, scopes: scopes, project_ids: project_ids,
                 expires_on: expires_on, token_digest: digest(token), token_prefix: token[0, SHOWN_LENGTH])
    record.instance_variable_set(:@token, token)
    record
  end

  def expired?
    !expires_on.nil? && expires_on < Date.current
  end

  def revoked?
    revoked_on.present?
  end

  def restricted_to_projects?
    !project_ids.nil?
  end

  def revoke!
    update_columns(revoked_on: Time.now) unless revoked?
  end

  # Kept at most once a minute: every API call would otherwise write to the database.
  def touch_last_used!(ip)
    return if last_used_on && last_used_on > LAST_USED_GRANULARITY.seconds.ago && last_used_ip == ip

    update_columns(last_used_on: Time.now, last_used_ip: ip.to_s[0, 45])
  end

  def as_payload(with_user: false)
    payload = { id: id, name: name, token_prefix: token_prefix, scopes: Array(scopes), project_ids: project_ids,
                expires_on: expires_on, created_on: created_on, last_used_on: last_used_on,
                last_used_ip: last_used_ip, expired: expired? }
    payload[:user] = { id: user.id, name: user.name } if with_user && user
    payload[:token] = token if token
    payload
  end
end
