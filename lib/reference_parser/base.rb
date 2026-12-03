# frozen_string_literal: true

class ReferenceParser::Base
  include ReferenceParser::Registration
  include ActionView::Helpers::TagHelper

  UNLIKELY_LINK_START = /\A[),;]/

  attr_accessor :options, :debugging, :dependency

  def initialize(options, debugging: false)
    @debugging = debugging
    @dependency = false
    @options = options&.[](slug) || {}
    @validation_and_persistence = @options.delete(:validation_and_persistence)
    @accumulated_context = {sections: Set.new, section_prefixes: Set.new}
  end

  def handles_lists?
    false
  end

  def clean_up_named_captures(captures, options: {})
  end

  def link_options(_citation)
    {class: default_link_classes, target: "_blank"}
  end

  def default_link_classes
    [slug, "external"].compact.join(" ")
  end

  def link_to(text, citation, options = {})
    return text.to_s.html_safe if text.blank?

    if (href = url(citation, options))
      content_tag(:a, text.html_safe, href: href.gsub("&amp;", "&"), **link_options_for(citation, options))
    else
      text.html_safe
    end
  end

  def slug
    type_slug
  end

  def type_slug
    self.class.name.to_s.split("::").last.underscore.to_sym
  end

  def depends_on_parser
    nil
  end

  def normalize_options(options)
  end

  def ignore?(citations, options: {})
    options[:ignore].call(citations) if options[:ignore]&.respond_to?(:call)
  end

  def suppressed?(citation, options: {})
    return false unless citation.is_a?(Hash) && (suppressions = options[:suppress]).present?

    hierarchy = citation[:hierarchy] || {}
    suppressions.any? do |suppression|
      suppression.all? do |key, value|
        (hierarchy.key?(key) ? hierarchy[key] : citation[key]).to_s == value.to_s
      end
    end
  end

  private

  def unlikely_link_start?(text)
    stripped = text.to_s.gsub(/<[^>]+>/, "")
    stripped.present? && stripped.match?(UNLIKELY_LINK_START)
  end

  def absolute?(url_options)
    !url_options[:relative] || url_options[:absolute]
  end

  def link_options_for(citation, options)
    result = link_options(citation)
    result = result.call(citation) if result.respond_to?(:call)

    to_delete = options.select { |k, v| !v }.keys
    result = options.reverse_merge(result).except(*to_delete)

    if (result[:target] == "_blank") && !result[:rel].present?
      result[:rel] = "noopener noreferrer"
      # this is done automatically by safe_target_blank for
      # link_to but cfr parser is using content tag to avoid
      # reversing href & class attribute order (breaking
      # existing test fixtures), patching it in here for the
      # moment
    end

    result.except(:on, :current, :absolute, :relative, :between, :compare, :default_scheme)
  end
end
