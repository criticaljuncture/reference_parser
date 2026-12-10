# frozen_string_literal: true

class ReferenceParser::Hierarchy
  RANKS = %i[title subtitle chapter subchapter part subpart subject_group section appendix]

  PARSED_RANKS = RANKS - %i[title subject_group appendix] + %i[paragraph]

  GENERATED_LEVEL_PATTERN = /ECFR[\da-z]+/

  include ReferenceParser::HierarchyContainer

  def self.citation(hierarchy, alias_hierarchy: nil, alias_text: nil, build_id: nil, current: true, date_format: nil, short: false, simple: false, title_date: nil)
    citation = []

    prefix = alias_text || "#{hierarchy[:title]} CFR"
    hierarchy = hierarchy.except(*alias_hierarchy.keys) if alias_hierarchy.present?
    citation << prefix

    case ReferenceParser::Hierarchy.deepest_level_in(hierarchy, ignore_generated: true)
    when :title
      citation = [alias_hierarchy || "Title #{hierarchy[:title]} of the CFR"]
    when :subtitle
      citation << "Subtitle #{hierarchy[:subtitle]}"
    when :chapter, :subchapter
      if hierarchy[:chapter]
        citation << "Chapter #{hierarchy[:chapter]}"
      elsif hierarchy[:subtitle]
        citation << "Subtitle #{hierarchy[:subtitle]}"
      end
      citation << "Subchapter #{hierarchy[:subchapter]}" if hierarchy[:subchapter].present?
    when :part, :subpart, :subject_group
      citation << "#{"Part " unless simple}#{hierarchy[:part]}" if hierarchy[:part].present?
      citation << "Subpart #{hierarchy[:subpart]}" if hierarchy[:subpart].present?
      citation << "- #{hierarchy[:subject_group_title] || hierarchy[:subject_group]}" if hierarchy[:subject_group_title].present? || hierarchy[:subject_group].present? && !short
    when :section
      citation << hierarchy[:section]
    when :appendix
      citation = ["#{hierarchy[:appendix]},", alias_text || "Title #{hierarchy[:title]}"]
    end

    case date_format
    when :proper
      if build_id.present?
        citation << " (for build #{build_id})"
      else
        reference_date = hierarchy.date.to_date
        citation << if reference_date < title_date
          " (in effect on #{reference_date.to_formatted_s(:us_standard)})"
        else
          " (up to date as of #{title_date.to_formatted_s(:us_standard)})"
        end
      end
    when :skip
      # noop
    else
      citation << " (#{hierarchy.date})" unless current
    end

    citation.join(" ")
  end

  def self.composite_from_hash(hierarchy)
    "#{hierarchy[:title]}:#{hierarchy[:subtitle]}:#{hierarchy[:chapter]}:#{hierarchy[:subchapter]}:#{hierarchy[:part]}:#{hierarchy[:subpart]}:#{hierarchy[:section_identifier] || hierarchy[:section] || hierarchy[:appendix]}"
  end

  def self.deepest_level_in(hierarchy, ignore_generated: false)
    return if hierarchy.blank?
    return :paragraph if hierarchy[:paragraph].present?

    RANKS.rfind do |level|
      hierarchy[level].present? && (!ignore_generated || !hierarchy[level].is_a?(String) || !GENERATED_LEVEL_PATTERN.match?(hierarchy[level]))
    end
  end

  def self.truncate(hierarchy, rank)
    hierarchy.slice(*ReferenceParser::Hierarchy.levels_at_or_above(rank))
  end

  def self.hash_from_composite(composite)
    return {} unless composite.present?

    hierarchy_from_composite = %i[title subtitle chapter subchapter part subpart section_identifier]
      .zip(composite.split(":")).to_h

    hierarchy_from_composite.delete_if { |k, v| v.blank? }
    if hierarchy_from_composite[:section_identifier]
      rank = /(appendix|\s)/i.match?(hierarchy_from_composite[:section_identifier]) ? :appendix : :section
      hierarchy_from_composite[rank] = hierarchy_from_composite[:section_identifier]
    end

    hierarchy_from_composite
  end

  def self.levels_at_or_above(rank)
    RANKS[0..RANKS.index(rank)]
  end

  def self.to_basic(hierarchy)
    (hierarchy.values_at(:title, :part) + [hierarchy.values_at(*%i[section appendix section_identifier]).compact.first]).join(":")
  end

  def appears_incomplete?(captures: {})
    # ranks explicitly listed by the replace definition are required
    result = PARSED_RANKS.detect do |rank|
      result = context_expected.include?(rank) && !@data[rank].present?
      result = false if result && (rank == :section) && @data[:appendix].present?
      result
    end

    # if the definition lists "in_suffix" then ranks listed by name in the
    # suffix capture are expected (ie: in this chapter, in this part)
    if context_expected.include?(:in_suffix)
      section_disposable_ranks = %i[chapter subchapter subpart]
      PARSED_RANKS.each do |rank|
        if captures[:suffix]&.downcase&.include?(rank.to_s)
          if !@data[rank].present? && # missing the listed rank
              !(section_disposable_ranks.include?(rank) && @data[:section].present?) && # section makes several ranks disposable
              !@potentially_misleading.include?(rank) # intentionally excluded
            result ||= rank
          end
          break if result
        end
      end
    end

    # title is always required
    result ||= :title unless @data[:title].present? || captures[:alias_hierarchies]&.detect { |hierarchy| hierarchy[:title].present? }

    puts "hierarchy_appears_incomplete? #{result} #{@data}" if @debugging && result
    result
  end

  def take_missing_from_context(captures: {})
    determine_available_from_context(captures: captures).each do |rank, reason|
      if context[rank].present? && !@data[rank].present?
        if reason == :potentially_misleading
          @potentially_misleading << rank
        else
          @data[rank] = context[rank]
        end
      end
    end
  end

  def source_handler
    case @options[:source]
    when :usc then ReferenceParser::Usc
    end
  end

  def cleanup!(expected: {}, captures: {})
    # drop any list or range related items that made it through
    if @data[:paragraph].present?
      @data[:paragraph].gsub!(ReferenceParser::HierarchyCaptures::LIST_EXAMPLES, "") if @data[:paragraph].include?("xample")
      @data[:paragraph].gsub!(/(?:sub)?paragraph/i, "")
    end
    @data.transform_values! do |value|
      list_items = /(\s+|,|;|:|or|and|&|through)+/i
      value.gsub(/\A#{list_items}/, "") # prefixed whitespace / list items
        .gsub(/#{list_items}\z/, "") # suffixed whitespace / list items
    end

    # hierarchy shouldn't contain unknowns
    @data.reject! { |k, v| v.blank? }

    @data[:title]&.gsub!(/\A0+/, "")

    if (match = /\A(?:chapter\s+(?<chapter>\d+)|chapters\s+(?<chapters_section>.+))\z/i.match(@data[:section].to_s.strip))
      if match[:chapter]
        @data[:chapter] = match[:chapter]
        @data.delete(:section)
      else
        @data[:section] = match[:chapters_section]
      end
    end

    decide_section_vs_part(expected: expected, captures: captures)

    slide_right(:prefixed_part, :part)
    slide_right(:prefixed_subpart, :subpart)
    slide_right(:prefixed_paragraph, :paragraph)

    # correct delimiting labels
    if @data[:section]&.match?(/\Aappendices/ix)
      @data[:section]&.gsub!(/\Aappendices/ix, "appendix")
      expected[:section_list_appendix_toggle] = true
    elsif expected[:section_list_appendix_toggle] && @data[:section]&.match?(/\A#{ReferenceParser::Cfr::APPENDIX_ID}\z/ixo)
      @data[:section] = "Appendix #{@data[:section]}"
    end

    slide_right(:section, :appendix) if expected[:appendix] || expected[:section_list_appendix_toggle] || /\A(Appendix|Table)/ix.match?(@data[:section])
    slide_right(:appendix, :table) if /Table/ix.match?(captures[:appendix_label])

    # drop list duplicated labels
    @data[:part]&.gsub!(/\s*parts?\s*/ix, "")
    @data[:part]&.sub!(/\s+et\s*seq\.?\z/i, "")
    @data[:section]&.gsub!(/\A§§\s*/x, "")

    @data.delete(:subpart) if @data[:appendix].present? && expected[:section_list_appendix_toggle]

    if @data[:paragraph].present?
      @data[:paragraph].gsub!(/(?:sub)?paragraph\s*/, "")
      @data[:paragraph] = @data[:paragraph].partition("through").first.strip if @data[:paragraph].include?("through")
    end

    slide_likely_paragraph_right(:section, :paragraph)

    @data.transform_values! { |value| ReferenceParser::Dashes.ascii(value) }

    if @data[:section].present?
      if @options[:source].nil? || @options[:source] == :cfr
        @data[:section] = @data[:section].sub(ReferenceParser::Cfr::SECTION_TRAILING_MODIFIER, "").strip
        expand_abbreviated_section_range! if captures[:section_label]&.include?("§§")
      end
      @data[:section] = @data[:section].gsub(/<\/?em>/, "")
      @data[:section] = source_handler.normalize_section_id(@data[:section]) if source_handler
      @data[:section].tr!(",", "")
      @data[:section] = source_handler.finalize_section_id(@data[:section]) if source_handler
    end

    self
  end

  def cleanup_authority_if_needed!
    return unless (section = @data[:section])

    if (match = section.match(/\A(.+?)(nt)\.?\z/i))
      @data[:section] = match[1]
      {section: "#{match[1]} note"}
    elsif (match = ReferenceParser::Cfr::TRAILING_MODIFIER_UNLABELED.match(section))
      base = section[0...match.begin(0)].strip
      modifier = match[0].strip.delete_suffix(".")
      modifier = "note" if modifier.match?(/\A(?:\(\s*notes?\s*\)|nt\.?)\z/i)
      @data[:section] = base
      {section: [base, modifier].join(" ").strip}
    end
  end

  def cleanup_list_ranges_if_needed!(repeated_capture: :section, processing_a_list: nil, previous_citation: nil)
    range_captures = %i[section part paragraph]
    effective_capture = repeated_capture
    effective_capture = :part if effective_capture == :section && !@data[effective_capture]
    [effective_capture, :paragraph].uniq.each do |effective_capture|
      value = @data[effective_capture]
      next unless value.present?
      puts Rainbow("cleanup_list_ranges_if_needed! ").blue + Rainbow(value.to_s).green + Rainbow(" (#{effective_capture}#{"/#{repeated_capture}" unless effective_capture == repeated_capture}) list? ").blue + Rainbow(processing_a_list ? "[Y]" : "[n]").send(processing_a_list ? :green : :red) if @debugging

      if range_captures.include?(effective_capture)
        if (value&.count("-") == 3) && (value&.count(".") == 2) && (items = value.split("-")) && (items.count == 4) && (items[0] == items[2])
          # potential range w/ dashed identifiers "100-1.100-100-1.111"
          items = items.each_slice(2).to_a.map { |a| a.join("-") }
          @data[effective_capture] = items.first.to_s.strip
          @data[:"#{effective_capture}_end"] = items.last.to_s.strip
        elsif /\bto\b|through/i.match?(value)
          items = value.split(/\bto\b|through/i).map(&:strip)
          if (effective_capture == :paragraph) || ReferenceParser::Guesses.seems_like_a_range?(items)
            puts Rainbow("cleanup_list_ranges_if_needed! \"#{items.first}\"-\"#{items.last}\" <= \"#{value}\"").blue if @debugging
            @data[effective_capture] = items.first.to_s.strip
            @data[:"#{effective_capture}_end"] = items.last.to_s.strip
          end
        elsif value&.include?("-") && !(value&.count(".") == 1) && !value.match?(/\A-\w+\z/i)
          items = value.split(/-|–|—/).map(&:strip)
          if (effective_capture == :paragraph) || ReferenceParser::Guesses.seems_like_a_range?(items)
            puts Rainbow("cleanup_list_ranges_if_needed! \"#{items.first}\"-\"#{items.last}\" <= \"#{value}\"").blue if @debugging
            @data[effective_capture] = items.first.to_s.strip
            @data[:"#{effective_capture}_end"] = items.last.to_s.strip
          end
        end
      elsif processing_a_list && (effective_capture == :subpart) && (@data[effective_capture]&.count(".") == 1)
        previous_alpha = !!((previous_citation&.[](:hierarchy)&.[](effective_capture) || "") =~ /\A[A-Z]+\z/)
        current_alpha = !!((@data[effective_capture] || "") =~ /\A[A-Z]+\z/)

        if previous_alpha != current_alpha
          # mixed list
          @data[:section] = @data[:subpart]
          @data[:part], _ = @data[:subpart].split(".", 2)
          @data.delete(:subpart)
          puts Rainbow("cleanup_list_ranges_if_needed! mixed list correction #{@data[:section]} (section <= subpart)").orange if @debugging
        end
      end
    end
  end

  def normalize_paragraph_ranges(text: nil, previous_citation: nil, captures: {}, processing_a_list: nil)
    previous_hierarchy = previous_citation&.[](:hierarchy) || {}

    if @data[:section].to_s.match?(/\A\d+[a-z]?\z/i)
      options[:mixed_paragraph_and_section_list] = false
    end

    if processing_a_list && (standalone_modifier = @data[:section].to_s.strip).match?(/\A(?:notes?|nt\.?|et\s*seq\.?|introductory\s+text)\z/i) &&
        previous_hierarchy[:section].present?
      @data[:section] = "#{previous_hierarchy[:section]} #{standalone_modifier}"
    end

    if processing_a_list && previous_hierarchy[:section].present?
      section = @data[:section].to_s.strip.sub(/\A(?:and|&)\s*/i, "")
      if (match = section.match(/\A-(\w+)\)?\z/i)) && previous_hierarchy[:section].include?("-")
        prefix = previous_hierarchy[:section].rpartition("-").first
        @data[:section] = "#{prefix}-#{match[1]}"
      end
    end

    # paragraph is section+paragraph?
    if options[:mixed_paragraph_and_section_list] || (processing_a_list && starts_with_a_section?(@data[:paragraph], section: @data[:section]))
      options[:mixed_paragraph_and_section_list] = true
      puts "normalize_paragraph_ranges removing section #{captures[:section]}" if @debugging
      captures.delete(:section)

      if @data[:section].present? && @data[:paragraph]&.start_with?(@data[:section])
        puts "normalize_paragraph_ranges removing section prefix from paragraph #{@data[:paragraph]} #{@data[:section]}" if @debugging
        @data[:paragraph].delete_prefix!(@data[:section])
      else
        original_section = @data[:section]
        @data.delete(:section)
        repartition(:section, "(", :paragraph)
        @data[:section] = previous_hierarchy[:section] || original_section unless @data[:section].present?
        puts "normalize_paragraph_ranges replacing section #{@data[:section]}" if @debugging
      end
    elsif processing_a_list && ends_with_a_paragraph?(@data[:section], paragraph: @data[:paragraph])
      # section is section+paragraph?
      repartition(:section, "(", :paragraph)
      @data[:section] = previous_hierarchy[:section] unless @data[:section].present?
      @data[:section] = @data[:section]&.strip
      puts "normalize_paragraph_ranges [section is section+paragraph] #{@data[:section]} #{@data[:paragraph]}" if @debugging
    elsif processing_a_list && @data[:section].blank? && @data[:paragraph].present? && @data[:paragraph].start_with?("(")
      @data[:section] = previous_hierarchy[:section] if previous_hierarchy[:section].present?
    end

    # paragraph is section?
    move_paragraph_to_section = ((@data[:paragraph]&.count("(") || 0) == 0) && (@data[:paragraph]&.include?(".") || ReferenceParser::Guesses.seems_like_a_range?([@data[:paragraph], @data[:section]].compact))
    if move_paragraph_to_section
      # this seems like the list has jumped back up to sections
      @data[:section] = @data[:paragraph]
      @data.delete(:paragraph)
      if @data[:paragraph_end].present?
        @data[:section_end] = @data[:paragraph_end]
        @data.delete(:paragraph_end)
      end
      puts "normalize_paragraph_ranges reverting paragraph to section #{@data[:section]} <= #{@data[:paragraph]}" if @debugging
    end

    normalize_paragraph_ranges_incorporate_prior(update: :paragraph, prior_example: previous_hierarchy[:paragraph], text: text, captures: captures)
    normalize_paragraph_ranges_incorporate_prior(update: :paragraph_end, prior_example: @data[:paragraph], text: text, captures: captures)

    # paragraphs rolled up into sections
    allow_rollup = captures[:rolled_up_paragraphs] || (options[:source] != :cfr)
    if allow_rollup && @data[:section]&.start_with?("(") &&
        (previous_hierarchy[:section]&.include?("(") || previous_hierarchy[:paragraph]&.include?("("))
      paragraph_range_suffix = [@data[:section], @data[:paragraph]].compact.join
      if paragraph_range_suffix.match?(/\)\s*-/)
        @data[:section] = previous_hierarchy[:section].partition("(").first + paragraph_range_suffix
        @data.delete(:paragraph)
        @data.delete(:paragraph_end)
      elsif !@data[:paragraph]
        slide_right(:section, :paragraph)
        @data[:section] = previous_hierarchy[:section].partition("(").first
      end
    end
  end

  def normalize_paragraph_ranges_incorporate_prior(prior_example:, text:, captures:, update: nil)
    if ((@data[update]&.count("(") || 0) == 1) &&
        ((prior_example&.count("(") || 0) > 1) &&
        (
          ((/and|&|or|through/ =~ text) || (/and|&|or|through/ =~ captures[update].to_s)) ||
          (options[:source] == :usc && text.include?(",")) ||
          update.to_s.end_with?("_end")
        )
      update_fragment = @data[update]
      update_level = ReferenceParser::Paragraph.guess_level(update_fragment)

      potential_update = if options[:source] == :usc && update_level == :upper_letters && prior_example.match?(/\([A-Z][^)]*\)(?:\([^)]*\))*\z/)
        prior_example.sub(/\([A-Z][^)]*\)(?:\([^)]*\))*\z/, "") + update_fragment
      else
        potential_prefix = prior_example.rpartition("(").first
        potential_prefix + update_fragment if ReferenceParser::Paragraph.guess_level(update_fragment) != ReferenceParser::Paragraph.guess_level(potential_prefix.rpartition("(").last)
      end

      if potential_update
        puts "normalize_paragraph_ranges #{potential_update} <= #{@data[update]}" if @debugging
        @data[update] = potential_update
      elsif @debugging
        puts "normalize_paragraph_ranges ignored same levels #{potential_update} <=/= #{@data[update]}"
      end
    end
  end

  def starts_with_a_section?(paragraph, section: nil)
    return unless paragraph.present?
    (section.present? && paragraph.start_with?(section)) || ((paragraph.index("(") || 0) > 0)
  end

  def ends_with_a_paragraph?(section, paragraph: nil)
    return unless section.present?
    match = /\([^T]\)\z/ix.match(section)
    match || (paragraph && section.end_with?(paragraph))
  end

  def to_href_hierarchy(expected: {}, captures: {})
    ReferenceParser::Hierarchy.new(@data.dup, options: @options, debugging: @debugging).cleanup_for_href(expected: expected, captures: captures)
  end

  def cleanup_for_href(expected: {}, captures: {})
    if (@data[:section] && !@data[:part]) || (@data[:part] && !@data[:section])
      part_section = @data.values_at(:section, :part).join
      if part_section.include?(".")
        @data[:part], _, @data[:section] = part_section.partition(".")
      else
        unless expected[:section]
          @data[:part] = part_section
          @data.delete(:section)
          puts Rainbow("cleanup_for_href deleting section").orange if @debugging
        end
      end
    end

    @data[:paragraph].gsub!(/\s*\(last\s*sentence\)\s*/ix, "") if @data[:paragraph].present?
    @data[:part].gsub!(/\s+notes?\z/i, "") if @data[:part]&.match?(/\s+notes?\z/i)

    drop_whitespace_and_italics(:part)
    drop_whitespace_and_italics(:paragraph)
    drop_whitespace_and_italics(:section)

    @data[:part].tr!(",", "") if @data[:part].present?
    @data[:section].tr!(",", "") if @data[:section].present?

    if @data[:appendix].present? || @data[:table].present?
      appendix = @data[:appendix] || @data[:table]
      appendix_label_values = captures.values_at(*%i[appendix_label]).join
      appendix = (appendix_label_values + appendix).strip if appendix_label_values.present?
      appendix = appendix.strip.delete_prefix(",").strip
      appendix << " to Part #{@data[:part]}" if @data[:part].present?
      appendix << ", Subpart #{@data[:subpart]}" if @data[:subpart].present? && @data[:table].present?
      @data[:appendix] = appendix.to_s.gsub(" ", "%20").gsub("appendix", "Appendix")
    end

    # from match 12 CFR § 275.206(a)(3)-3 expecting "/on/2021-05-17/title-12/section-275.206(a)(3)-3"
    slide_left(:section, :paragraph) if ReferenceParser::Dashes::ANY.match?(@data[:paragraph])

    slide_right(:paragraph, :sublocators) # url uses "sublocators"

    puts Rainbow("cleanup_for_href #{self}").blue if @debugging

    self
  end

  def finish!
    return unless (appendix = @data[:appendix]).present?

    stripped = appendix.gsub(/appendix/i, "").strip
    @data[:appendix] = stripped.presence || appendix
  end

  private

  def determine_available_from_context(captures: {})
    results = {}

    results[:title] = :present if context[:title] && !@data[:title].present? &&
      context_expected.include?(:title)

    if context[:section] && !@data[:section].present? &&
        (@data[:paragraph].present? || @data[:subpart].present?) &&
        (context_expected.include?(:section) ||
        context_expected.include?(:in_suffix) && captures[:suffix]&.downcase&.include?("section"))
      results[:section] = :present
    elsif context[:appendix] && !@data[:section].present? &&
        (@data[:paragraph].present? || @data[:subpart].present?) &&
        (context_expected.include?(:section) ||
        context_expected.include?(:in_suffix) && captures[:suffix]&.downcase&.include?("section"))
      results[:appendix] = :present
    end

    %i[chapter subchapter part].each do |rank|
      if (reason = determine_rank_usability(rank: rank, captures: captures, existing: results, exclude_sub: (rank != :part)))
        results[rank] = reason
      end
    end

    puts "determine_available_from_context \"#{results}\" context_expected \"#{context_expected}\"" if @debugging
    results
  end

  def determine_rank_usability(rank:, captures:, existing:, exclude_sub: true)
    reason = nil

    if context[rank] && !@data[rank].present? # rank is available in the context, but not yet populated
      if (rank == :part) && (@data[:paragraph].present? || @data[:subpart].present? || (@data[:section].present? && !@data[:section]&.include?("."))) && context_expected.include?(:part)
        reason ||= :not_expecting_lower_rank_below_part
      end

      if @data[:paragraph].present? || @data[:subpart].present? || @data[:part].present?
        if ((rank == :chapter) && !@data[:section].present? && !existing.include?(:section) && !context_expected.include?(:section)) ||
            ((rank == :subchapter) && !data[:section].present? && !context_expected.include?(:section) && !context_expected.include?(:chapter) && !existing.include?(:chapter))
          reason ||= :not_expecting_lower_rank
        end
      end

      if context_expected.include?(:in_suffix) && (!exclude_sub || !captures[:suffix]&.downcase&.include?("sub#{rank}")) && captures[:suffix]&.downcase&.include?(rank.to_s)
        reason ||= if rank == :part && (section = captures[:section]).present? && section.include?(".") && !section.include?(context[:part])
          :potentially_misleading
        else
          :due_to_suffix
        end
      end
    end

    puts "adding #{rank} from context (#{reason})" if reason && @debugging
    reason
  end

  def decide_section_vs_part(expected: {}, captures: {})
    if !@data[:part] && @data[:section]
      if @options[:prefer_part] && !@data[:section]&.include?(".")
        skip_prefer_part = captures[:section_label]&.include?("§") ||
          (expected[:appendix] && !@data[:appendix])
        repartition(:part, ".", :section, drop_divider: true) unless skip_prefer_part
      elsif expected[:part]
        # take section if missing part & expecting it
        slide_left(:part, :section)
        slide_left(:part_end, :section_end)
      end
    end
  end

  private

  def expand_abbreviated_section_range!
    match = @data[:section].match(/\A(\d+)\.(\d+)-(\d+)\z/)
    return unless match

    part, first, last = match.captures
    return unless first.to_i < last.to_i && ReferenceParser::Guesses.numbers_similarish?([first, last])

    @data[:section] = "#{part}.#{first}"
    @data[:section_end] = "#{part}.#{last}"
  end
end
