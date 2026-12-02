# frozen_string_literal: true

require_relative "test_helper"
require "cli/command_registry/command"

class TestCommandDependencyKwargs < Minitest::Test
  class Receiver
    def keyword_only(required_dep:, optional_dep: "default", ctx: nil)
      { required_dep:, optional_dep:, ctx: }
    end

    attr_reader :calls

    def raises_inside(**)
      @calls = @calls.to_i + 1
      raise ArgumentError, "wrong number of arguments (given 1, expected 0)"
    end

    def no_ctx = :plain
  end

  # A dependency passed positionally to a keyword-only method reaches it
  # through dependency_kwargs. A nil one is still a value, and dropping it
  # there reads to the callee as a missing keyword.
  def test_required_nil_dependency_is_still_passed_through
    command = Master::CLI::CommandRegistry::Command.new(Receiver.new, :keyword_only, nil, "explicit optional")
    result = command.call(nil)

    assert_nil result[:required_dep]
    assert_equal "explicit optional", result[:optional_dep]
  end

  def test_optional_nil_dependency_falls_back_to_default
    command = Master::CLI::CommandRegistry::Command.new(Receiver.new, :keyword_only, "req", nil)
    result = command.call(nil)

    assert_equal "req", result[:required_dep]
    assert_equal "default", result[:optional_dep]
  end

  # An ArgumentError the command itself raises is its own failure: it runs once and surfaces,
  # never re-run under a guessed signature.
  def test_an_argument_error_inside_the_command_is_not_retried
    receiver = Receiver.new
    command = Master::CLI::CommandRegistry::Command.new(receiver, :raises_inside)

    assert_raises(ArgumentError) { command.call({}) }
    assert_equal 1, receiver.calls
  end

  def test_a_method_without_ctx_is_called_without_it
    assert_equal :plain, Master::CLI::CommandRegistry::Command.new(Receiver.new, :no_ctx).call({})
  end
end
