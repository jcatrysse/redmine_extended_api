# frozen_string_literal: true

require_relative 'permissions'
require_relative 'access'

module RedmineExtendedApi
  module Sprintly
    # SPR-4696: personal API tokens for integrations.
    #
    # A user who holds `api.tokens` creates a token for themselves with a subset of their
    # Sprintly permissions (`scopes`) and, optionally, a list of their projects. The token is sent
    # as `Authorization: Bearer sprt_pat_…`; redmine_openid_connect hands such a header to
    # `authenticate` instead of asking Keycloak about it.
    #
    # What the token may do is never more than its user may: core Redmine 7 narrows every
    # permission check and every visibility query by `User#oauth_scope` (role permissions ∩
    # scope), and the patches below narrow them further to the token's projects. Both are applied
    # to the user's live roles on every request, so taking a permission away from the user takes
    # it away from all their tokens at once.
    module ApiTokens
      PERMISSION = 'api.tokens'
      ADMIN_PREFIX = 'admin.'

      class InvalidError < StandardError
        attr_reader :errors

        def initialize(errors)
          @errors = errors
          super(errors.join(', '))
        end
      end

      module_function

      def token?(value)
        value.to_s.start_with?(SprintlyApiToken::PREFIX)
      end

      # The user the token signs in, with its scope and projects applied, or nil. A token that is
      # revoked, expired, unknown or belongs to a locked user signs nobody in. Core Redmine before
      # 7 has no OAuth scope to narrow permissions with, so there a token is refused outright.
      def authenticate(value, ip: nil)
        return nil unless token?(value) && User.method_defined?(:oauth_scope=)

        record = SprintlyApiToken.usable.find_by(token_digest: SprintlyApiToken.digest(value))
        return nil unless record

        user = User.active.find_by(id: record.user_id)
        return nil unless user

        user.oauth_scope = oauth_scope_for(record, user)
        user.sprintly_api_token = record
        record.touch_last_used!(ip)
        user
      end

      # The Redmine permissions the token's scopes stand for, plus the public ones every signed-in
      # request has (as core does for OAuth applications). `:admin` only for an administrator who
      # gave the token `admin.access`; without it core never treats the request as an admin's.
      def oauth_scope_for(record, user)
        scopes = Array(record.scopes).map(&:to_s)
        scope = Redmine::AccessControl.public_permissions.map(&:name)
        scope |= Permissions.redmine_permissions_for(scopes)
        scope |= [:admin] if scopes.include?(Access::ADMIN_PERMISSION) && user_admin?(user)
        scope
      end

      # Whether `user` may create tokens: an administrator, or anyone with `api.tokens` in their
      # global role or in a role they hold in some project.
      def may_issue?(user)
        return false unless user.is_a?(User) && user.logged?
        return true if user_admin?(user)

        held_permissions(user).include?(PERMISSION)
      end

      # Every Sprintly permission the user holds anywhere — what a token of theirs may be given.
      # An administrator may do everything, so every permission; anyone else what their global
      # role and project roles give, `admin.*` aside (Access.granted_permissions).
      def held_permissions(user)
        return Permissions::APP_PERMISSIONS.dup if user_admin?(user)

        data = Store.read
        ids = data ? Access.global_permissions(user, data) : []
        ids |= Access.app_permissions_of_roles(user.memberships.preload(:roles).flat_map(&:roles))
        Access.granted_permissions(user, ids)
      end

      # Never `api.tokens` itself: a token does not manage tokens.

      def issuable_scopes(user)
        held_permissions(user) - [PERMISSION]
      end

      # A validated new token; raises InvalidError with every problem found.
      def build(user, attrs)
        name = attrs[:name].to_s.strip
        scopes = Array(attrs[:scopes]).map(&:to_s).uniq
        project_ids = attrs.key?(:project_ids) && !attrs[:project_ids].nil? ? Array(attrs[:project_ids]).map(&:to_i).uniq : nil
        # `expires_on: null` (or left out) is a token that does not expire, as the user chose.
        never = attrs[:expires_on].nil?
        expires_on = never ? nil : parse_date(attrs[:expires_on])

        errors = []
        errors << 'Name cannot be blank' if name.empty?
        errors << "Name is too long (maximum is #{SprintlyApiToken::NAME_MAX} characters)" if name.length > SprintlyApiToken::NAME_MAX
        errors << 'Choose at least one permission' if scopes.empty?
        not_held = scopes - issuable_scopes(user)
        errors << "Permissions you do not have: #{not_held.join(', ')}" if not_held.any?
        if project_ids
          errors << 'Choose at least one project' if project_ids.empty?
          foreign = project_ids - user.memberships.pluck(:project_id)
          errors << "Projects you are not a member of: #{foreign.join(', ')}" if foreign.any?
          errors << 'An administrator token cannot be limited to projects' if scopes.any? { |id| id.start_with?(ADMIN_PREFIX) }
        end
        unless never
          if expires_on.nil?
            errors << 'Expiry date is invalid'
          elsif expires_on <= Date.current || expires_on > Date.current + SprintlyApiToken::MAX_DAYS
            errors << "Expiry date must be between tomorrow and #{SprintlyApiToken::MAX_DAYS} days from today"
          end
        end
        raise InvalidError, errors if errors.any?

        SprintlyApiToken.issue(user: user, name: name, scopes: scopes, project_ids: project_ids&.sort, expires_on: expires_on)
      end

      def parse_date(value)
        Date.iso8601(value.to_s)
      rescue ArgumentError
        nil
      end

      # The admin flag itself, not `admin?`: under a token `admin?` already depends on the scope.
      def user_admin?(user)
        user.read_attribute(:admin) == true
      end

      # SPR-4696: the token's projects, applied where core's OAuth scope does not reach.
      module UserPatch
        attr_accessor :sprintly_api_token

        # Redmine 7.0.2 has only the writer, so `try(:oauth_scope)` in the global check read nil
        # and let the token through; 7.0.3 adds this same reader.
        def oauth_scope
          @oauth_scope
        end

        def sprintly_token_project_ids
          token = sprintly_api_token
          token&.restricted_to_projects? ? Array(token.project_ids) : nil
        end

        def allowed_to?(action, context, options = {}, &block)
          ids = sprintly_token_project_ids
          if ids
            return false if context.is_a?(Project) && !ids.include?(context.id)
            # Creating projects is not about any project the token is limited to.
            return false if context.nil? && options[:global] && global_only_action?(action)
          end
          super
        end

        private

        def global_only_action?(action)
          names = action.is_a?(Hash) ? Redmine::AccessControl.permissions.select { |p| p.actions.include?("#{action[:controller]}/#{action[:action]}") }.map(&:name) : [action.to_sym]
          names.any? && (names - Permissions::GLOBAL_CORE).empty?
        end
      end

      # Visibility queries (issues, wiki, time, projects...) go through allowed_to_condition.
      # Redmine 7.0.2 builds it from the user's roles alone; 7.0.3 also asks the OAuth scope.
      # Asking it here too keeps a token's lists inside what it was given on either.
      module ProjectClassPatch
        def allowed_to_condition(user, permission, options = {}, &block)
          statement = super
          scope = user.respond_to?(:oauth_scope) ? user.oauth_scope : nil
          return '1=0' if scope && !user.admin? && !scope.include?(permission.to_sym)

          ids = user.respond_to?(:sprintly_token_project_ids) ? user.sprintly_token_project_ids : nil
          return statement unless ids

          scoped = ids.empty? ? '1=0' : "#{Project.table_name}.id IN (#{ids.map(&:to_i).join(',')})"
          "(#{statement}) AND (#{scoped})"
        end
      end
    end
  end
end
