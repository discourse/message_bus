# frozen_string_literal: true

class MessageBus::Audience
  class << self
    def build(type, id = nil, any_of: nil)
      return load("in" => [type.to_s, validate_ids(type, id, any_of)]) if !id.nil? || !any_of.nil?
      return type if type.is_a?(self)
      return load("everyone" => true) if type == :everyone
      return load("any" => []) if type == :server_only

      raise ArgumentError,
            "expected MessageBus.audience with an ID, :server_only, or :everyone if any visitor may read the message, " \
              "got #{type.is_a?(Symbol) ? "#{type.inspect} without an ID" : type.class}"
    end

    def load(rule)
      new(rule)
    end

    private :new

    private

    def validate_ids(type, id, any_of)
      raise ArgumentError, "use any_of: for a list of #{type} IDs" if id.is_a?(Array)
      raise ArgumentError, "expected one #{type} ID or any_of:, not both" if !id.nil? && !any_of.nil?
      raise ArgumentError, "any_of: must be an array of #{type} IDs" if !any_of.nil? && !any_of.is_a?(Array)

      ids = any_of || [id]
      invalid = ids.reject { |value| value.is_a?(Integer) || value.is_a?(String) }
      return ids if invalid.empty?

      raise ArgumentError, "expected Integer or String #{type} IDs, got #{invalid.map(&:class).uniq.join(", ")}"
    end
  end

  attr_reader :rule

  def initialize(rule)
    @rule = rule
  end

  def and(...)
    combine("all", self.class.build(...))
  end

  def or(...)
    combine("any", self.class.build(...))
  end

  def include?(**audience_ids)
    match?(rule, audience_ids)
  end

  def types
    types_in(rule).uniq
  end

  def ==(other)
    other.is_a?(self.class) && rule == other.rule
  end

  private

  def combine(operator, other)
    rules = [rule, other.rule].flat_map do |nested|
      nested.is_a?(Hash) && nested[operator]&.any? ? nested[operator] : [nested]
    end
    self.class.load(operator => rules)
  end

  def match?(rule, audience_ids)
    return false if !rule.is_a?(Hash)

    operator, value = rule.first
    case operator
    when "everyone"
      true
    when "in"
      type, ids = value
      own = audience_ids[type.to_sym]
      own.is_a?(Array) ? ids.intersect?(own) : !own.nil? && ids.include?(own)
    when "all"
      value.any? && value.all? { |nested| match?(nested, audience_ids) }
    when "any"
      value.any? { |nested| match?(nested, audience_ids) }
    else
      false
    end
  end

  def types_in(rule)
    return [] if !rule.is_a?(Hash)

    operator, value = rule.first
    case operator
    when "in"
      [value.first.to_sym]
    when "all", "any"
      value.flat_map { |nested| types_in(nested) }
    else
      []
    end
  end
end
