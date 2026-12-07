require 'monitor'

module Para
  class ComponentsConfiguration
    class UndefinedComponentTypeError < StandardError; end
    class ComponentTooDeepError < StandardError; end

    # Errors that signal the cached component state went stale, usually after a
    # schema migration, a database reset or when a component class was unloaded
    # by the code reloader. When one of these is raised while resolving a
    # component, we reset the caches (and optionally reload the tree) and retry
    # instead of letting it bubble up and break rails commands or the server.
    #
    RELOADABLE_ERRORS = [
      ActiveRecord::RecordNotFound,
      ActiveRecord::StatementInvalid,
      ActiveRecord::SubclassNotFound,
      ActiveModel::MissingAttributeError,
      NameError
    ].freeze

    # Path to the app's `config/components.rb`, set by the engine. Used to
    # rebuild the components tree when auto-reloading after a stale lookup.
    #
    attr_accessor :components_config_path

    # Serializes redraws, which can be triggered at runtime by any web server
    # thread whose component lookup misses (see `resolve_component`). Reentrant
    # so that a redraw triggered while drawing, in the same thread, can't
    # deadlock.
    #
    DRAW_LOCK = Monitor.new

    # The tree is drawn into a separate list and only swapped in once complete,
    # because the sections list is shared by every thread : other threads
    # rendering the admin navigation meanwhile keep reading the previous full
    # tree instead of an empty or partial one, and a draw failing midway leaves
    # the previous tree untouched.
    #
    def draw(&block)
      return unless components_installed?

      DRAW_LOCK.synchronize do
        Para::LogConfig.with_log_level(:fatal) do
          # Restored once done, so a draw nested in this one doesn't make the
          # outer draw lose its own list.
          enclosing_drawn_sections = @drawn_sections
          @drawn_sections = []

          begin
            eager_load_components!
            instance_eval(&block)

            @sections = @drawn_sections
          ensure
            @drawn_sections = enclosing_drawn_sections
          end

          reset!
          build
        end
      end
    end

    def section(*args, &block)
      (@drawn_sections || sections) << Section.new(*args, &block)
    end

    def sections
      @sections ||= []
    end

    def method_missing(method, *args, &block)
      if (component = resolve_component(method))
        component.tap(&ActiveDecorator::Decorator.instance.method(:decorate))
      else
        super
      end
    end

    def respond_to_missing?(method, include_private = false)
      # Answer respond_to? from the current state only: never trigger a reload
      # just to probe whether a component exists.
      !resolve_component(method, reload: false).nil? || super
    end

    # Clears the memoized identifier -> database id maps and the per-request
    # resolved instance caches, so the next lookup rebuilds against fresh data.
    # Keeps the in-memory section/component definitions (pure Ruby, schema
    # independent) untouched.
    #
    def reset!
      @sections_ids_hash = nil
      @components_ids_hash = nil
      RequestStore.store[:components_cache] = nil
      RequestStore.store[:sections_cache] = nil
    end

    # Re-runs the app's `config/components.rb` to rebuild the whole components
    # tree from scratch. Returns true on success, false if the file is missing
    # or the reload itself fails (e.g. schema still mid-migration).
    #
    def reload!
      path = components_config_path
      return false unless path && File.exist?(path.to_s)

      load(path.to_s)
      true
    rescue *RELOADABLE_ERRORS
      false
    end

    def section_for(identifier)
      if (section = sections_cache[identifier])
        section
      else
        sections_cache[identifier] = if (section_id = sections_ids_hash[identifier])
                                       Para::ComponentSection.find(section_id)
                                     else
                                       Para::ComponentSection.find_by(identifier: identifier)
                                     end
      end
    end

    # Resolves a component by identifier while healing stale caches. It covers
    # both failure modes seen after a schema migration or a code reload:
    #
    #   * `component_for` raises a RELOADABLE_ERROR (stale id, missing column,
    #     unloaded STI subclass) ;
    #   * `component_for` returns nil because the ids hash is empty/stale, which
    #     would otherwise surface as `undefined method 'xxx'` from method_missing.
    #
    # On the first failure it resets the caches and -- in auto-reload mode --
    # rebuilds the tree from config/components.rb, then retries once. If the
    # component still can't be found it returns nil, letting method_missing
    # raise the usual NoMethodError for genuinely unknown components.
    #
    def resolve_component(identifier, reload: true, retried: false)
      component = component_for(identifier)
      return component if component
      return nil if retried || !reload

      heal_components_cache!
      resolve_component(identifier, reload: reload, retried: true)
    rescue *RELOADABLE_ERRORS => error
      return nil if retried || !reload

      log_components_failure(error)
      heal_components_cache!
      resolve_component(identifier, reload: reload, retried: true)
    end

    def component_for(identifier)
      if (component = components_cache[identifier])
        component
      else
        components_cache[identifier] = if (component_id = components_ids_hash[identifier])
                                         Para::Component::Base.find(component_id)
                                       else
                                         Para::Component::Base.find_by(identifier: identifier)
                                       end
      end
    end

    # The tree can be missing a configuration while the component itself resolves
    # from the database, for instance when the app skipped drawing at boot because
    # migrations were pending : nothing else would trigger a redraw until restart,
    # so the tree is rebuilt once before giving up.
    #
    def component_configuration_for(identifier)
      configuration = find_component_configuration(identifier)
      return configuration if configuration || !Para.config.components_auto_reload

      reload!
      find_component_configuration(identifier)
    end

    def sections_ids_hash
      @sections_ids_hash ||= {}.with_indifferent_access
    end

    def components_ids_hash
      @components_ids_hash ||= {}.with_indifferent_access
    end

    private

    def find_component_configuration(identifier)
      sections.each do |section|
        section.components.each do |component|
          # If one of the section component has the searched identifier return it
          return component if component.identifier.to_s == identifier.to_s

          component.child_components.each do |child_component|
            # If one of the component children has the searched identifier return it
            return child_component if child_component.identifier.to_s == identifier.to_s
          end
        end
      end

      # Return nil if the identifier was not found
      nil
    end

    # Drops the stale caches and, when auto-reload is enabled, rebuilds the
    # whole components tree before the lookup is retried.
    #
    def heal_components_cache!
      reset!
      reload! if Para.config.components_auto_reload
    end

    def log_components_failure(error)
      Rails.logger.warn(
        "Para components lookup failed (#{error.class}: #{error.message}).\n" \
        'Resetting the components cache and retrying.'
      )
    end

    def build
      sections.each_with_index do |section, index|
        section.refresh(position: index)
        sections_ids_hash[section.identifier] = section.model.id

        section.components.each do |component|
          components_ids_hash[component.identifier] = component.model.id

          component.child_components.each do |child_component|
            components_ids_hash[child_component.identifier] = child_component.model.id
          end
        end
      end
    end

    # Only store sections cache for the request duration to avoid expired
    # references to AR objects between requests
    #
    def sections_cache
      RequestStore.store[:sections_cache] ||= {}.with_indifferent_access
    end

    # Only store components cache for the request duration to avoid expired
    # references to AR objects between requests
    #
    def components_cache
      RequestStore.store[:components_cache] ||= {}.with_indifferent_access
    end

    def components_installed?
      tables_exist = %w[component/base component_section].all? do |name|
        Para.const_get(name.camelize).table_exists?
      end

      unless tables_exist
        Rails.logger.warn(
          "Para migrations are not installed.\n" \
          'Skipping components definition until next app reload.'
        )
      end

      tables_exist
    rescue ActiveRecord::NoDatabaseError
      false # Do not load components when the database is not installed
    end

    # Eager loads every file ending with _component.rb that's included in a
    # $LOAD_PATH directory which ends in "/components"
    #
    # Note : This allows not to process too many folders, but makes it harder to
    # plug gems into the components system
    #
    def eager_load_components!
      $LOAD_PATH.each do |path|
        next unless path.match(%r{/#{Para.config.components_directory}$})

        glob = File.join(path, '**', '*_component.rb')

        Dir[glob].each do |file|
          load(file)
        end
      end
    end

    class Section
      attr_accessor :identifier, :model

      def initialize(identifier, &block)
        self.identifier = identifier.to_s
        instance_eval(&block)
      end

      def component(*args, **options, &block)
        components << Component.new(*args, **options, &block)
      end

      def components
        @components ||= []
      end

      def refresh(attributes = {})
        self.model = ComponentSection.where(identifier: identifier).first_or_initialize
        model.assign_attributes(attributes)
        model.save!

        components.each_with_index do |component, index|
          component.refresh(component_section: model, position: index)
        end
      end
    end

    class Component
      attr_accessor :identifier, :type, :shown_if, :options, :model, :parent

      def initialize(identifier, type_identifier, shown_if: nil, **options, &block)
        @identifier = identifier.to_s
        @type = Para::Component.registered_components[type_identifier]
        @options = options
        @shown_if = shown_if
        @parent = options.delete(:parent)

        # Build child components if a block is provided
        instance_eval(&block) if block

        return if type

        raise UndefinedComponentTypeError, "Undefined Para component : #{type_identifier}. " +
                                           'Please ensure that your app or gems define this component type.'
      end

      def component(*args, **child_options, &block)
        # Do not allow nesting components more than one level as the display of illimited
        # child nesting deepness is not implemented
        raise ComponentTooDeepError, 'Cannot nest components more than one level' if parent

        child_component_options = child_options.merge(parent: self)
        child_components << Component.new(*args, **child_component_options, &block)
      end

      def child_components
        @child_components ||= []
      end

      def refresh(attributes = {})
        @model = type.where(identifier: identifier).first_or_initialize
        model.update_with(attributes.merge(options_with_defaults))
        model.save!

        child_components.each_with_index do |child_component, child_index|
          child_component.refresh(component_section: nil, position: child_index)
        end
      end

      # Ensures unset :configuration store options are set to nil to allow
      # removing a configuration option from the components.rb file
      #
      def options_with_defaults
        configurable_keys = type.local_stored_attributes.try(:[], :configuration) || []
        configurable_keys += options.keys
        configurable_keys.uniq!

        options_with_defaults = {}

        # Assign parent component resource to the final attribute options, assigning nil
        # if the `:parent` option is empty, to allow extracting a component from its
        # parent by just moving the component call outside of its parent block.
        options_with_defaults[:parent_component] = parent&.model

        configurable_keys.each_with_object(options_with_defaults) do |key, hash|
          hash[key] = options[key]
        end
      end
    end
  end
end
