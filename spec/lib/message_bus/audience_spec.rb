# frozen_string_literal: true

require_relative '../../spec_helper'

describe MessageBus::Audience do
  let(:moderators) { MessageBus.audience(:group, 2) }
  let(:readers) { MessageBus.audience(:user, any_of: [7, 9]).or(:group, 42) }

  it "matches a client that has one of the IDs" do
    MessageBus.audience(:user, any_of: [1, 2]).include?(user: 2).must_equal true
    MessageBus.audience(:user, 1).include?(user: 2, group: [1], client: "1").must_equal false
    MessageBus.audience(:group, any_of: [1, 2]).include?(group: [2, 3]).must_equal true
    MessageBus.audience(:group, 1).include?(user: 1, group: [3]).must_equal false
    MessageBus.audience(:client, "abc").include?(client: "abc").must_equal true
    MessageBus.audience(:client, "abc").include?(client: "def").must_equal false
  end

  it "narrows the audience with and" do
    audience = moderators.and(readers)

    readers.and(:group, 2).include?(user: 7, group: []).must_equal false
    readers.and(:group, 2).include?(user: 7, group: [2]).must_equal true
    audience.include?(user: 5, group: [2]).must_equal false
    audience.include?(user: 7, group: []).must_equal false
    audience.include?(user: 7, group: [2]).must_equal true
    audience.include?(user: 5, group: [2, 42]).must_equal true
  end

  it "widens the audience with or" do
    audience = moderators.or(readers)

    audience.include?(user: 5, group: [2]).must_equal true
    audience.include?(user: 7).must_equal true
    audience.include?(user: 5, group: [3]).must_equal false
  end

  it "includes anonymous clients only when it is for everyone" do
    MessageBus.audience(:everyone).include?.must_equal true
    MessageBus.audience(:server_only).include?.must_equal false
    readers.include?.must_equal false
  end

  it "includes nobody when there are no IDs" do
    MessageBus.audience(:user, any_of: []).include?(user: 1).must_equal false
    MessageBus.audience(:group, any_of: []).include?(group: [1]).must_equal false
  end

  it "rejects missing, invalid or ambiguous IDs" do
    assert_raises(ArgumentError) { MessageBus.audience(:user) }
    assert_raises(ArgumentError) { MessageBus.audience(:user, nil) }
    assert_raises(ArgumentError) { MessageBus.audience(:user, any_of: nil) }
    assert_raises(ArgumentError) { MessageBus.audience(:user, any_of: 7) }
    assert_raises(ArgumentError) { MessageBus.audience(:user, 7, any_of: [8]) }
    assert_raises(ArgumentError) { MessageBus.audience(:user, Object.new) }
    assert_raises(ArgumentError) { MessageBus.audience(:group, any_of: [1, nil]) }
    assert_raises(ArgumentError) { MessageBus.audience(user: 7) }
    assert_raises(ArgumentError) { moderators.and(nil) }

    error = assert_raises(ArgumentError) { MessageBus.audience(:group, [1, 2]) }
    error.message.must_equal "use any_of: for a list of group IDs"
  end

  it "keeps its meaning when stored as JSON" do
    audience = moderators.and(readers)

    MessageBus::Audience.load(JSON.parse(audience.rule.to_json)).must_equal audience
  end

  it "can be read back from JSON when it combines many audiences" do
    %i[and or].each do |operator|
      audience = (1..100).map { |id| MessageBus.audience(:group, id) }.reduce(operator)

      MessageBus::Audience.load(JSON.parse(JSON.dump(audience.rule))).must_equal audience
    end
  end

  it "includes nobody when the stored rule is missing or unknown" do
    [nil, {}, [], { "all" => [] }, { "roles" => [1] }].each do |rule|
      MessageBus::Audience.load(rule).include?(user: 1, group: [1], client: "1").must_equal false
    end
  end

  it "has no types when it was loaded from a message of an older version" do
    MessageBus::Audience.load(nil).types.must_equal []
  end
end
