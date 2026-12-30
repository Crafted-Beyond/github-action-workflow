require "fileutils"
require "minitest/autorun"
require "open3"
require "tmpdir"
require "yaml"

ROOT = File.expand_path("..", __dir__)
WORKFLOW = YAML.load_file(File.join(ROOT, ".github/workflows/tofu.yml"))

class TofuWorkflowTest < Minitest::Test
  def setup
    @jobs = WORKFLOW.fetch("jobs")
    @validation = @jobs.fetch("validate-request").fetch("steps").first.fetch("run")
    @env = {
      "ACTION" => "destroy",
      "EVENT_NAME" => "workflow_dispatch",
      "REF" => "refs/heads/main",
      "APPLY_BRANCH" => "main",
      "ENVIRONMENT" => "prod",
      "STATE_PATH" => "example/prod",
      "CONFIRMATION" => "example/prod"
    }
  end

  def run_validation(overrides = {})
    Open3.capture3(@env.merge(overrides), "bash", "-c", @validation)
  end

  def test_destroy_request_validation
    [
      [{}, true],
      [{ "ACTION" => "destroy-plan", "CONFIRMATION" => "" }, true],
      [{ "ACTION" => "plan", "EVENT_NAME" => "pull_request" }, true],
      [{ "ACTION" => "apply" }, true],
      [{ "ACTION" => "destroy", "CONFIRMATION" => "wrong" }, false],
      [{ "ACTION" => "destroy", "CONFIRMATION" => "" }, false],
      [{ "ACTION" => "destroy-plan", "EVENT_NAME" => "pull_request" }, false],
      [{ "ACTION" => "destroy", "EVENT_NAME" => "push" }, false],
      [{ "ACTION" => "destroy", "REF" => "refs/heads/feature" }, false],
      [{ "ACTION" => "destroy-plan", "ENVIRONMENT" => "" }, false],
      [{ "ACTION" => "invalid" }, false]
    ].each do |overrides, success|
      stdout, stderr, status = run_validation(overrides)
      assert_equal success, status.success?, "#{overrides.inspect}: #{stdout} #{stderr}"
    end
  end

  def test_workflow_routes_destroy_plans_and_guards_missing_state
    plan = @jobs.fetch("plan")
    apply = @jobs.fetch("apply")
    assert_equal "validate-request", plan.fetch("needs")
    assert_includes apply.fetch("if"), "inputs.action == 'destroy'"
    assert_includes apply.fetch("if"), "needs.plan.outputs.has_changes == 'true'"
    [plan, apply].each do |job|
      steps = job.fetch("steps")
      state = steps.find { |step| step["id"] == "state" }
      guard = steps.find { |step| step["name"] == "Require existing state for destruction" }
      refute_nil state
      assert_includes guard.fetch("if"), "steps.state.outputs.state_exists != 'true'"
      assert_includes guard.fetch("run"), "exit 1"
      plan_step = steps.find { |step| step["uses"]&.include?("/tofu-plan@") }
      assert_includes plan_step.fetch("with").fetch("destroy"), "inputs.action"
    end
    assert_includes apply.fetch("environment"), "inputs.environment"
  end

  def test_plan_action_passes_destroy_flag_only_for_destroy
    action_path = File.join(ROOT, ".github/actions/tofu-plan")
    action = YAML.load_file(File.join(action_path, "action.yml"))
    script = action.fetch("runs").fetch("steps").first.fetch("run")
    [false, true].each do |destroy|
      Dir.mktmpdir do |dir|
        stub = File.join(dir, "tofu")
        File.write(stub, <<~SH)
          #!/bin/bash
          printf '%s\\n' "$*" >> "$COMMANDS"
          if [ "$1" = show ] && [ "$2" = -json ]; then
            echo '{"resource_changes":[]}'
          elif [ "$1" = show ]; then
            echo 'No changes'
          fi
        SH
        FileUtils.chmod(0o755, stub)
        env = {
          "PATH" => "#{dir}:#{ENV.fetch("PATH")}",
          "COMMANDS" => File.join(dir, "commands"),
          "RUNNER_TEMP" => dir,
          "GITHUB_ACTION_PATH" => action_path,
          "GITHUB_OUTPUT" => File.join(dir, "output"),
          "GITHUB_STEP_SUMMARY" => File.join(dir, "summary"),
          "GITHUB_SHA" => "123456789",
          "DESTROY" => destroy.to_s,
          "VAR_FILE" => "",
          "TITLE" => "example/prod"
        }
        stdout, stderr, status = Open3.capture3(env, "bash", "-c", script, chdir: dir)
        assert status.success?, "#{stdout}\n#{stderr}"
        plan = File.readlines(env.fetch("COMMANDS")).find { |line| line.start_with?("plan ") }
        refute_nil plan
        assert_equal destroy, plan.split.include?("-destroy")
        assert_includes plan, "-out=tfplan"
      end
    end
  end
end
