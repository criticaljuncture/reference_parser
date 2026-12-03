# frozen_string_literal: true

require "active_support"
require "active_support/core_ext/module/delegation"
require "active_support/core_ext/hash"
require "action_view"
require "timeout"
require "zeitwerk"

loader = Zeitwerk::Loader.for_gem
loader.setup

class ReferenceParser
  class ParseError < StandardError; end

  class ParseTimeout < StandardError; end

  def initialize(only: nil, except: [], options: {})
    @options = (options || {}).dup
    @requested_parser_types = [expand_requested_parser_types(only || @options[:only]) || default_parser_types].flatten - except
    @timeout = @options.delete(:timeout) || 20
    @include_unlinked = @options.delete(:include_unlinked)
    @mutate_captures = @options.delete(:mutate_captures)
    @html_aware = @options[:html_awareness] != :none
    @debugging = false
    @parsers, @dependencies = parsers_for(@requested_parser_types)
    @parsers.each { |parser| parser.normalize_options(build_options(parser, @options, {})) }
  end

  def hyperlink(text, options: {}, default: {})
    perform(text, timeout: options.delete(:timeout)) do |parser, citation|
      build_link(parser, citation, citation[:text], build_options(parser, options, default))
    end
  end

  def each(text, options: {}, default: {}, &block)
    puts Rainbow("ReferenceParser#each ").dark.blue + Rainbow(text.to_s).blue if @debugging
    perform(text, timeout: options.delete(:timeout), options: options) do |parser, citation|
      original_text = citation[:text]
      citation[:link] = build_link(parser, citation, citation[:text], build_options(parser, options, default))
      yield(citation, parser.slug) if block && (@include_unlinked || (citation[:link] != citation[:text]))
      citation[:link] = build_link(parser, citation, citation[:text], build_options(parser, options, default)) if citation[:text] != original_text
      citation[:link]
    end
  end

  def segments(text, options: {}, default: {})
    source = text.to_s
    citations = []
    each(source, options: options, default: default) { |citation| citations << citation.dup }

    results, cursor = [], 0
    citations.each do |citation|
      start = source.index(citation[:text], cursor)
      next unless start

      results << {text: source[cursor...start]} if start > cursor
      results << {text: citation[:text], citation: citation}
      cursor = start + citation[:text].length
    end
    results << {text: source[cursor..]} if cursor < source.length
    results
  end

  def render(parser_details, options: {}, default: {})
    result = "".html_safe
    parser_details.each do |parser, details|
      parser = new_parser(parser)
      details[:citations].each do |citation|
        citation = citation.to_h.symbolize_keys
        result << build_link(parser, citation, parser.title_for(citation), build_options(parser, options, default))
      end
    end
    result
  end

  def self.cfr_parser
    @cfr_parser ||= ReferenceParser.new(only: %i[cfr])
  end

  def self.cfr_best_guess_hierarchy_parser
    @cfr_best_guess_hierarchy_parser ||= ReferenceParser.new(only: :cfr, options: {cfr: {best_guess: true, allow_aliases: true, prefer_part: true}})
  end

  def self.cfr_best_guess_hierarchy(text)
    cfr_best_guess_hierarchy_parser.guess_hierarchy(text)
  end

  def self.cfr_best_guess_hierarchies(text)
    cfr_best_guess_hierarchy_parser.guess_hierarchies(text)
  end

  def guess_hierarchy(text)
    guess_hierarchies(text, first: true).first
  end

  def guess_hierarchies(text, first: false)
    guesses = []
    each(text) do |citation|
      if (guess = citation[:hierarchy])
        guesses << cleanup_guess(guess, citation)
      elsif (guess = citation[:ambiguous])
        guess.each do |ambiguous_guess|
          guesses << cleanup_guess(ambiguous_guess, citation)
        end
      end
      break if first
    end

    raise ParseError unless guesses.present?

    guesses
  end

  private

  def cleanup_guess(guess, citation)
    return unless guess

    guess = guess.compact
    if guess[:appendix].present? && (href_appendix = citation.dig(:href_hierarchy, :appendix))
      guess[:appendix] = href_appendix.gsub("%20", " ")
    end
    if guess[:paragraph].present?
      guess[:paragraph] = "#{ReferenceParser::Cfr.section_string(guess)}#{guess[:paragraph]}"
    end
    guess
  end

  def default_parser_types
    %i[usc email dfars_pgi cfr federal_register executive_order public_law patent url]
  end

  def expand_requested_parser_types(requested_parser_types)
    case requested_parser_types
    when :authorities
      %i[executive_order federal_register usc public_law] + ReferenceParser::Authority.slugs
    else
      requested_parser_types
    end
  end

  def new_parser(parser_type)
    case parser_type
    when Class
      parser_type
    when Symbol
      "ReferenceParser::#{parser_type.to_s.titleize.tr(" ", "")}".constantize
    end.new(@options, debugging: @debugging)
  end

  def parsers_for(parser_types)
    parsers, dependencies = [], []
    parser_types.map do |parser_type|
      parser = new_parser(parser_type)
      if parser.depends_on_parser && !parser_types.include?(parser.depends_on_parser)
        dependencies << parser.depends_on_parser
        parsers << new_parser(parser.depends_on_parser).tap { |p| p.dependency = true }
      end
      parsers << parser
    end
    [parsers, dependencies]
  end

  def determine_effective_parser(parser, citation)
    return parser if !citation[:source] || (parser&.slug == citation[:source])
    result = @parsers.detect { |parser| parser.slug == citation[:source] }
    yield(result) if result && block_given?
    result
  end

  def perform(text, options: {}, timeout: nil, &block)
    return text || "" unless text && replacements.present?
    Timeout.timeout(timeout || @timeout) do
      text = replace_patterns(text, options: options, &block)
    end

    text
  rescue Timeout::Error
    puts "timeout @options #{@options}" if @debugging
    raise ParseTimeout
  end

  def replacements
    @replacements ||= replacements_for(@options)
  end

  def merged_patterns
    @merged_patterns ||= merge_patterns_from(replacements)
  end

  def cfr
    return @cfr if defined?(@cfr)
    @cfr = @parsers.find { |parser| parser.is_a?(ReferenceParser::Cfr) }
  end

  def replace_patterns(text, options: {}, &block)
    @references = []
    searchable_text = text.to_str
    return text unless searchable_text

    tag_context = ReferenceParser::TagContext.new(searchable_text, @html_aware)
    replacement_regexps = {}

    searchable_text.gsub(merged_patterns) do
      match = Regexp.last_match
      result = nil
      full_pre_match = nil
      lazy_full_pre_match = -> { full_pre_match ||= searchable_text.byteslice(0, match.byteoffset(0)[0]) }

      tag_context.consider(match)

      if !@html_aware || tag_context.linkable?
        if cfr&.redundant_usc_note_match?(match[0], pre_match: lazy_full_pre_match)
          result = match[0]
        else
          replacements.each.with_index do |replacement, index|
            regexp = replacement_regexps.fetch(replacement) { replacement_regexps[replacement] = replacement.regexp }
            next unless regexp

            pattern_match = match[0].match(regexp)
            next unless pattern_match&.begin(0)&.zero?

            named_captures = pattern_match.named_captures.symbolize_keys

            puts Rainbow("[#{index}] matched #{replacement.pattern_slug ? ":#{replacement.pattern_slug}" : "<missing slug>"} \"#{match[0]}\"").green if @debugging

            replacement_options = build_options(replacement.parser, @options, {})
            replacement_options[:include_unlinked] = true if @include_unlinked
            replacement_options[:pattern_slug] = replacement.pattern_slug if replacement.pattern_slug.present?
            replacement_options[:pre_match] = tag_context.pre_match if replacement.will_consider_pre_match?
            if %i[lax_usc_list_continuation lax_list_replacements].include?(replacement.pattern_slug)
              replacement_options[:full_pre_match] = lazy_full_pre_match
            end
            replacement_options[:post_match] = tag_context.post_match if replacement.will_consider_post_match?

            @mutate_captures&.call(named_captures, source: replacement.parser.slug, pattern_slug: replacement.pattern_slug, context: options[:context])
            citations = replacement.clean_up_named_captures(named_captures, options: replacement_options)
            citations = :skip if replacement.ignore?(citations, options: build_options(replacement.parser, @options, {}))
            next if citations == :skip

            citations = named_captures unless citations.is_a?(Array) || citations.is_a?(Hash)
            citations = [citations] unless citations.is_a?(Array)

            linked_any = false
            citations&.each do |citation|
              original_citation_text = citation.values_at(:prefix, :text, :suffix).compact.join
              skip = false
              effective_parser = determine_effective_parser(replacement.parser, citation) do |effective_parser|
                effective_options = build_options(effective_parser, @options, {})
                replacement_options.merge!(effective_options)
                skip = (effective_parser.clean_up_named_captures(citation, options: replacement_options) == :skip) ||
                  effective_parser.ignore?([citation], options: effective_options)
              end
              skip ||= effective_parser&.suppressed?(citation, options: build_options(effective_parser, @options, {}))
              if skip
                result ||= "".html_safe
                result << original_citation_text.html_safe
                next
              end

              citation.delete(:final_loop)
              if effective_parser && @requested_parser_types.include?(effective_parser.type_slug)
                citation_result = nil
                if block
                  citation[:source] ||= effective_parser.slug
                  citation[:text] = citation[:text] || match[0]
                  prefix = citation[:prefix] || ""
                  prefix_spacers, suffix_spacers = eject_spacers_from_tag(citation[:text], aggressive: effective_parser.handles_lists?)
                  suffix = citation[:suffix] || ""
                  citation_result = "".html_safe <<
                    prefix <<
                    prefix_spacers <<
                    (yield(effective_parser, citation) || "") <<
                    suffix_spacers <<
                    suffix.html_safe
                end
                if citation_result
                  result ||= "".html_safe
                  result << citation_result
                  citation[:result] = citation_result
                  linked_any = true
                end
              else
                unlinked = citation.values_at(*%i[prefix text suffix]).compact.join
                if unlinked.present?
                  result ||= "".html_safe
                  result << unlinked.html_safe
                end
                citation = {text: match[0], result: match[0]}
              end
            end
            result = nil unless linked_any
            if result && (unconsumed = match[0][pattern_match.end(0)..].to_s).present?
              result << unconsumed.html_safe
            end
            break
          end
        end
      end

      Thread.pass

      result || match[0]
    end.html_safe # !?
  end

  ALL_DIVIDER_PATTERN = /(?<split>(?:,|;|\s+|and|&|or|through)+)/ix
  TRAILING_PATTERN = /[\s,;]+/ix
  TRAILING_HTML_ENTITY_OR_ATTRIBUTE = /
    (?:
      &\#?[0-9a-zA-Z]+;
      |
      [0-9a-zA-Z]+=[0-9a-zA-Z]+;
    )
    \z
  /x

  def eject_spacers_from_tag(text, aggressive: false)
    prefix = suffix = ""

    pattern = aggressive ? ALL_DIVIDER_PATTERN : TRAILING_PATTERN

    prefix_match = /\A#{pattern}/.match(text)
    if prefix_match
      text.delete_prefix!(prefix_match[0])
      prefix = prefix_match[0]
    end

    suffix_match = /#{pattern}\z/.match(text)
    if suffix_match && !TRAILING_HTML_ENTITY_OR_ATTRIBUTE.match?(text)
      text.delete_suffix!(suffix_match[0])
      suffix = suffix_match[0]
    end

    [prefix, suffix]
  end

  def build_options(parser, options, default)
    return default unless parser
    default.merge(options[parser.slug] || {})
  end

  def build_link(parser, citation, str, options)
    parser.link_to(str, citation, options)
  end

  def merge_patterns_from(replacements)
    patterns = replacements.filter_map(&:regexp)
    Regexp.union(patterns)
  end

  def replacements_for(options)
    all = @parsers.flat_map(&:replacements)

    if @debugging
      debug = all.select { |r| r.debug_pattern? }
      if debug.present?
        puts "merged pattern \n #{merge_patterns_from(debug)}"
        return debug
      end
    end

    # move prepend_pattern replacements to the front
    prepended, other = all.partition(&:prepend_pattern?)

    # check if_clauses
    results = [prepended, other].flatten.select do |replacement|
      case replacement.if_clause
      when nil, false
        true
      when Symbol
        replacement.parser&.send(replacement.if_clause, build_options(replacement.parser, options, {}))
      end
    end

    results.compact
  end
end

loader.eager_load
