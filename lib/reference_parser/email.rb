# frozen_string_literal: true

class ReferenceParser::Email < ReferenceParser::Base
  AUTO_EMAIL_LOCAL_RE = /[\w.!#$%&'*\/=?^`{|}~+-]/
  replace(/(?<email>(?<!#{AUTO_EMAIL_LOCAL_RE})[\w.!#$%+-]\.?#{AUTO_EMAIL_LOCAL_RE}*@[\w-]+(?:\.[\w-]+)+)/o, pattern_slug: :email)

  # Known-bad addresses in published documents => corrected address
  CORRECTIONS = {
    "bademail@foo.gov.gov" => "bademail@foo.gov"
  }.freeze

  def link_to(text, citation, _options = {})
    email = CORRECTIONS.fetch(citation[:email], citation[:email])
    content_tag(:a, text, {href: "mailto:#{CGI.escape(email).gsub("%40", "@")}", class: "email"})
  end
end