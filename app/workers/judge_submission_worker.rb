# BigDecimal to avoid rounding (evaluator giving partial marks will output a decimal number)
require "bigdecimal"
require "bigdecimal/util"

class JudgeSubmissionWorker < ApplicationWorker
  extend GCWorkerMiddleware

  default_queue :judge

  def self.judge(submission, queue: nil, delay: 0)
    rejudging = !submission.weighted_score.nil?
    priority = rejudging ? 1 : 0
    user = submission.user
    if user.competing? && Pundit.policy(user, submission).show?
      if rejudging # re-judging, later submissions are more important
        later = Submission
          .where(problem_id: submission.problem_id, user_id: submission.user_id)
          .where("created_at > ?", submission.created_at)
          .count
        priority = 18 - [later * 2, 10].min
      else # first time judging, earlier submissions get better priority (so other people get a chance to have their stuff judged)
        prev = Submission
          .where(problem_id: submission.problem_id, user_id: submission.user_id)
          .where("created_at < ?", submission.created_at)
          .count

        priority = 20 - [prev, 10].min
      end
    end
    put({id: submission.id}, queue: queue, delay: delay, priority: priority)
  end

  def self.perform(job)
    result = new.perform(job.data["id"])
    job.complete
  end

  def perform(submission_id)
    self.submission = Submission.find(submission_id)
    self.exe_filename = submission.language.exe_filename
    judge_start_time = Time.now
    result = judge

    submission.with_lock do # This block is called within a transaction,
      submission.reload # todo: fetch only columns needed
      submission.judge_log = result.to_json
      submission.maximum_points = maximum_points
      submission.points = result["points"]
      submission.judged_at = judge_start_time
      submission.save
    end
  rescue => e
    unless submission.nil?
      submission.reload
      submission.judge_log = {"error" => {"message" => e.message, "backtrace" => e.backtrace}, "status" => 2}.to_json
      submission.save
    end
    raise
  end

  EvalFileName = "eval"
  OutputBaseLimit = 1024 * 1024 * 2

  attr_accessor :submission, :exe_filename

  def initialize
  end

  def maximum_points
    @maxpoints ||= problem.test_sets.map(&:points).inject(&:+)
  end

  def judge
    result = {}
    setup_judging do
      if submission.language.compiled
        result["compile"] = compile!(submission.source, submission.language, exe_filename) # possible caching
        return result.merge!(grade_compile_error(result["compile"])) if result["compile"]["stat"] != 0 # error
      else
        File.open(File.expand_path(exe_filename, tmpdir), "w") { |f| f.write(submission.source) }
      end

      run_command = submission.language.run_command(exe_filename)

      if problem.evaluator.nil?
        eval_command = nil
      else
        eval_command = if problem.evaluator.language.nil?
          "./#{EvalFileName}"
        else
          problem.evaluator.language.run_command(EvalFileName)
        end

        if problem.evaluator.language&.compiled
          evaluator_compilation = compile!(problem.evaluator.source, problem.evaluator.language, EvalFileName) # possible caching
          return result.merge!("evaluator_compile" => evaluator_compilation, "status" => 2) if evaluator_compilation["stat"] != 0 # error
        else
          File.open(File.expand_path(EvalFileName, tmpdir), "w") do |file|
            file.chmod(0o700)
            file.write(problem.evaluator.source.gsub(/\r\n?/, "\n"))
          end
        end
      end

      result["test_cases"] = {}
      result["test_sets"] = {}

      resource_limits = {mem: memory_limit * 1024, time: time_limit, extra_time: extra_time, wall_time: wall_time, stack: stack_limit, processes: submission.language.processes}

      # prerequisites
      prereqs = problem.test_cases.where(id: problem.prerequisite_sets.joins(:test_case_relations).select("test_case_relations.test_case_id"))

      prereqs.each do |test_case|
        result["test_cases"][test_case.id] = judge_test_case(test_case, run_command, eval_command, resource_limits) unless result["test_cases"].has_key?(test_case.id)
      end

      problem.prerequisite_sets.each do |test_set|
        result["test_sets"][test_set.id] = grade_test_set(test_set, result["test_cases"])
      end

      unless problem.prerequisite_sets.empty?
        result["prerequisites"] = preres = grade_prerequisites(result["test_sets"])
        return result.merge("status" => preres["status"], "points" => 0) if preres["status"] != 0
        return result.merge("status" => 0, "points" => 0) if preres["evaluation"] == 0 # partial marks in all test cases fulfill prerequisite requirements
      end

      # test cases
      (problem.test_cases - prereqs).each do |test_case|
        result["test_cases"][test_case.id] = judge_test_case(test_case, run_command, eval_command, resource_limits) unless result["test_cases"].has_key?(test_case.id)
      end

      # test sets
      problem.test_sets.each do |test_set|
        result["test_sets"][test_set.id] = grade_test_set(test_set, result["test_cases"]) unless result["test_sets"].has_key?(test_set.id)
      end

      result.merge!(grade_submission(result["test_sets"], preres))
    end
    result
  end

  private
  attr_accessor :problem, :box, :interactive_boxes, :tmpdir

  def time_limit
    problem.time_limit || 0.001
  end

  def memory_limit
    problem.memory_limit || 0.001
  end

  def stack_limit
    0 # no stack limit - TODO: add stack limit field to problems
    # StackLimit = 1024 * X # X MB
  end

  def extra_time
    Submission::CLASSIFICATION[:inefficient] == submission.classification ? time_limit * 2 : [time_limit * 0.5, (20.0 / [problem.test_cases.count, 1.0].max)].min
  end

  def wall_time
    time_limit * 2 + extra_time + 1
  end

  def setup_judging
    self.problem = submission.problem
    self.box = Isolate.new
    self.interactive_boxes = Array.new(problem.evaluator&.interactive_processes || 0) { Isolate.new }
    Dir.mktmpdir do |tmpdir|
      self.tmpdir = tmpdir
      yield
    end
  ensure
    box.send(:destroy) if !box.nil?
    interactive_boxes.each do |box|
      box.send(:destroy) if !box.nil?
    end if !interactive_boxes.nil?
  end

  def compile!(source, language, output)
    result = language.compile(box, source, output, mem: 393216, wall_time: 60, open_files: 128)
    FileUtils.copy(box.expand_path(output), File.expand_path(output, tmpdir)) if result["stat"] == 0
    result
  ensure
    box.clean!
  end

  def judge_test_case(test_case, run_command, eval_command, resource_limits)
    if problem.evaluator&.interactive_processes&.positive?
      result = run_interactive(test_case, run_command, eval_command, resource_limits)
    else
      result = run_test_case(test_case, run_command, resource_limits)
      result['evaluator'] = evaluate_output(test_case, result['output'], result['output_size'], eval_command)
    end
    result['log'] = truncate_output(result['log']) # log only a small portion
    result['output'] = truncate_output(result['output'].slice(0,100)) # store only a small portion
    result
  end

  def run_test_case(test_case, run_command, resource_limits = {})
    FileUtils.copy(File.expand_path(exe_filename, tmpdir), box.expand_path(exe_filename))
    stream_limit = OutputBaseLimit + test_case.output.bytesize * 2
    run_opts = resource_limits.reverse_merge(output_limit: stream_limit, clean_utf8: true)
    if submission.input.nil?
      run_opts[:stdin_data] = test_case.input
    else
      box.fopen(submission.input, "w") { |f| f.write(test_case.input) }
    end
    r = {}
    (r["output"], r["output_size"]), (r["log"], r["log_size"]), (r["box"],), r["meta"], r["stat"] = box.capture5(run_command, run_opts)
    r["stat"] = r["stat"].exitstatus
    r["time"] = [r["meta"]["time"], time_limit.to_f].min
    unless submission.output.nil?
      if box.exist?(submission.output)
        box.fopen(submission.output) { |f| r["output"], r["output_size"] = box.read_pipe_limited(f, stream_limit) }
      else
        r["output"] = ""
        r["output_size"] = 0
      end
    end
    r
  ensure
    box.clean!
  end

  def evaluate_output(test_case, output, output_size, eval_command)
    stream_limit = OutputBaseLimit + test_case.output.bytesize * 2
    if output_size > stream_limit
      return {"evaluation" => 0, "log" => "Output exceeded the streamsize limit of #{stream_limit}.", "meta" => {"status" => "OK"}}
    end
    expected = conditioned_output(test_case.output)
    actual = conditioned_output(output)
    if eval_command.nil?
      {"evaluation" => (actual == expected ? 1 : 0), "meta" => {"status" => "OK"}}
    else
      r = {}
      FileUtils.copy(File.expand_path(EvalFileName, tmpdir), box.expand_path(EvalFileName))
      resource_limits = {mem: 524288, time: time_limit * 3 + 15, wall_time: time_limit * 3 + 30}
      box.fopen("actual", "w") { |f| f.write(actual) } # DEPRECATED
      box.fopen("input", "w") { |f| f.write(test_case.input) } # DEPRECATED
      box.fopen("expected", "w") { |f| f.write(expected) } # DEPRECATED
      deprecated_args = "input actual expected" # DEPRECATED
      eval_output = nil
      str_to_pipe(test_case.input, expected) do |input_stream, output_stream|
        run_opts = resource_limits.reverse_merge(:processes => true, 3 => input_stream, 4 => output_stream, :stdin_data => actual, :output_limit => OutputBaseLimit + test_case.output.bytesize * 4, :clean_utf8 => true, :inherit_fds => true)
        (stdout,), (r["log"], r["log_size"]), (r["box"],), r["meta"], status = box.capture5("#{eval_command} #{deprecated_args}", run_opts)
        r["log"] = truncate_output(r["log"])
        return r.merge("stat" => 2, "box" => 'Output was not a valid UTF-8 encoding\n' + r["box"]) unless output.force_encoding("UTF-8").valid_encoding?
        eval_output = stdout.strip.split(nil, 2)
        r["stat"] = status.exitstatus
      end
      if eval_output.empty? # DEPRECATED
        if r["stat"] == 1 && r["meta"]["status"] == "RE" && r["meta"]["exitcode"] == 1 # DEPRECATED
          r["evaluation"] = 0
          r["meta"]["status"] = "OK"
        end
        r["evaluation"] = 1 if r["stat"] == 0 # DEPRECATED
      else
        r["evaluation"] = eval_output[0].to_d
        r["message"] = truncate_output(eval_output[1] || "")
        r.delete("evaluation") if r["meta"]["status"] != "OK"
      end
      r["message"] = "No output.\n#{r["message"]}" if output == ""
      r
    end
  ensure
    box.clean!
  end

  def run_interactive(test_case, run_command, eval_command, resource_limits)
    stream_limit = OutputBaseLimit + test_case.output.bytesize*2
    num_processes = problem.evaluator.interactive_processes

    metafiles = []
    boxfiles = []
    logfiles = []
    manager_pipes = []
    user_pids = []

    interactive_boxes.each_with_index do |box, index|
      FileUtils.copy(File.expand_path(exe_filename, tmpdir), box.expand_path(exe_filename))
      metafiles << Tempfile.new('metafile')
      boxfiles << Tempfile.new('boxfile')
      logfiles << box.tmpfile
      manager_to_user = IO.pipe
      user_to_manager = IO.pipe
      manager_pipes << [user_to_manager[0], manager_to_user[1]]

      run_opts = resource_limits.merge(:meta => metafiles.last.path, :err => boxfiles.last, :in => manager_to_user[0], :out => user_to_manager[1], :stderr => logfiles.last)
      box_run_command = run_command
      if num_processes > 1
        box_run_command += " " + index.to_s
      end
      user_pids << box.spawn_command(box_run_command, run_opts)

      manager_to_user[0].close
      user_to_manager[1].close
    end

    expected = conditioned_output(test_case.output)
    FileUtils.copy(File.expand_path(EvalFileName, tmpdir), box.expand_path(EvalFileName))
    manager_resource_limits = { :mem => 524288, :time => num_processes * time_limit + 15, :wall_time => num_processes * wall_time + 30 }

    eval_output = nil
    eval_result = {}
    actual_output_file = Tempfile.new('actual_output')
    actual_output_file.unlink
    str_to_pipe(expected) do |output_stream|
      run_opts = manager_resource_limits.merge(:processes => true, 3 => actual_output_file, 4 => output_stream, :stdin_data => test_case.input, :output_limit => OutputBaseLimit + test_case.output.bytesize*4, :clean_utf8 => true, :inherit_fds => true)
      manager_pipes.each_with_index do |pipes, index|
        run_opts.merge!(index * 2 + 5 => pipes[0], index * 2 + 6 => pipes[1])
      end
      (stdout,), (eval_result['log'],eval_result['log_size']), (eval_result['box'],), eval_result['meta'], status = box.capture5("#{eval_command}", run_opts)
      eval_result['log'] = truncate_output(eval_result['log'])
      eval_output = stdout.strip.split(nil,2)
      eval_result['stat'] = status.exitstatus
    end

    manager_pipes.each do |pipes|
      pipes[0].close
      pipes[1].close
    end

    if eval_output.empty?
      eval_result.delete('evaluation') # error
    else
      eval_result['evaluation'] = eval_output[0].to_d
      eval_result['message'] = truncate_output(eval_output[1] || "")
    end

    r = { 'evaluator' => eval_result }

    r['stat'] = 0
    user_pids.each do |pid|
      exit_status = Process.detach(pid).value.exitstatus
      r['stat'] = r['stat'].nonzero? || exit_status
    end

    metafiles.each do |metafile|
      metafile.open
      meta = Isolate.parse_meta(metafile.read)

      if r['meta'].nil?
        r['meta'] = meta
      else
        # Merge execution stats
        r['meta']['time'] += meta['time']
        r['meta']['time-wall'] = [r['meta']['time-wall'], meta['time-wall']].max
        r['meta']['cg-mem'] += meta['cg-mem'] if meta.has_key?('cg-mem')
        r['meta']['max-rss'] += meta['max-rss']

        # Use first non-OK status and related values
        if r['meta']['status'] == 'OK' && meta['status'] != 'OK'
          r['meta']['status'] = meta['status']
          r['meta']['killed'] = meta['killed'] if meta.has_key?('killed')
          r['meta']['exitcode'] = meta['exitcode'] if meta.has_key?('exitcode')
          r['meta']['exitsig'] = meta['exitsig'] if meta.has_key?('exitsig')
          r['meta']['message'] = meta['message'] if meta.has_key?('message')
        end
      end
      metafile.close
    end

    # Check for MLE/TLE based on merged execution stats
    if r['meta']['status'] == 'OK'
      if (r['meta']['cg-mem'] || r['meta']['max-rss']).to_f > memory_limit*1024
        r['meta']['status'] = 'SG'
        r['meta']['exitsig'] = 9
        r['meta']['message'] = "Memory Limit Exceeded"
        r['stat'] = 1
      elsif r['meta']['time'] > time_limit.to_f
        r['meta']['status'] = 'TO'
        r['meta']['message'] = "Time Limit Exceeded"
        r['stat'] = 1
      end
    end

    r['box'] = ''
    boxfiles.each do |boxfile|
      boxfile.open
      r['box'] << boxfile.read
      boxfile.close
    end

    r['log'] = ''
    r['log_size'] = 0
    interactive_boxes.zip(logfiles).each do |box, logfile|
      stderr = File.open(box.expand_path(logfile)) { |f| box.read_pipe_limited(f, stream_limit) }
      (log, log_size) = box.clean_utf8(stderr)
      r['log'] << log
      r['log_size'] += log_size
    end
    r['log'] = truncate_output(r['log'])

    actual_output_file.rewind
    actual_output, actual_output_size = box.read_pipe_limited(actual_output_file, stream_limit)
    r['output'] = truncate_output(box.clean_utf8(actual_output))
    r['output_size'] = actual_output_size

    r['time'] = [r['meta']['time'],time_limit.to_f].min
    r['meta']['cg-mem'] = [r['meta']['cg-mem'],memory_limit*1024].min if r['meta'].has_key?('cg-mem')
    r['meta']['max-rss'] = [r['meta']['max-rss'],memory_limit*1024].min

    return r
  ensure
    metafiles.each(&:close!)
    boxfiles.each(&:close!)
    actual_output_file.close! if !actual_output_file.nil?
    interactive_boxes.each(&:clean!)
    box.clean!
  end

  def grade_test_set test_set, evaluated_test_cases
    result = {"cases" => []}
    pending, error, sig = false, false, false
    evaluations = test_set.test_case_relations.map do |relation|
      id = relation.test_case_id
      result["cases"] << id
      next pending = true unless evaluated_test_cases.has_key?(id)
      test = evaluated_test_cases[id]
      break error = true if ((test["evaluator"] || {})["meta"] || {})["status"] != "OK" || !test["evaluator"].has_key?("evaluation")
      sig = true if test["stat"] != 0
      test["evaluator"].fetch("evaluation", 0)
    end

    result["status"] = 0
    result["status"] = 1 if pending
    result["status"] = 2 if error
    if result["status"] == 0
      # test set = min case score
      result["evaluation"] = evaluations.push(1).min
      result["evaluation"] = 0 if sig # any signal/runtime error/timeout fails the test set
      result["score"] = (test_set.points * result["evaluation"]).to_d * 100 / maximum_points
    end
    result
  end

  def grade_prerequisites(graded_sets)
    sets = graded_sets.values_at(*problem.prerequisite_set_ids)
    r = {}
    r["status"] = combined_status(sets)
    r["evaluation"] = sets.map { |s| s["evaluation"] }.sum.to_d / sets.size if r["status"] == 0
    r
  end

  def grade_submission(graded_sets, preres = nil)
    result = {}
    result["prerequisites"] = preres = grade_prerequisites(graded_sets) if preres.nil? && !problem.prerequisite_set_ids.empty?
    test_sets = problem.test_sets
    sets = graded_sets.values_at(*test_sets.map(&:id))
    result["status"] = combined_status(sets)
    if result["status"] == 0
      numerator = test_sets.map { |s| (graded_sets[s.id]["evaluation"] * s.points) }.inject(&:+).to_d
      result["evaluation"] = numerator / maximum_points
      result["points"] = numerator
      result["score"] = if maximum_points == 0
        0
      else
        preres.nil? || preres["evaluation"] != 0 ? (result["evaluation"] * 100).floor.to_i : 0
      end
      result["evaluation"] = result["evaluation"].to_f # potential rounding issue
    end
    result
  end

  def combined_status(sets)
    [*sets.map { |s| s["status"] }, sets.compact.count < sets.count ? 1 : 0].max
  end

  def grade_compile_error(compiled)
    case compiled["stat"]
    when 0
      {"status" => 1} # pending
    when 1
      {"status" => 0, "evaluation" => 0.0, "score" => 0, "points" => 0.to_d}
    else
      {"status" => 2} # errored
    end
  end

  # Utility methods
  def str_to_pipe(*strings)
    pipes = strings.map do |str|
      r, w = IO.pipe
      Thread.new do # to avoid full pipe deadlocks
        begin
          w.write(str)
        rescue Errno::EPIPE
        ensure
          w.close
        end
      end
      r
    end
    result = yield(*pipes)
    pipes.each(&:close)
    result
  end

  def conditioned_output output
    # canonicalize based on how it looks - remove trailing whitespace, keep leading whitespace
    output.split("\n").map { |s| s.rstrip }.join("\n").rstrip << "\n"
  end

  def truncate_output output
    self.class.truncate_output(output)
  end

  def self.truncate_output output
    output.slice(0, 100).split("\n", -1).take(10).join("\n").tap do |out|
      out << "..." if out.size < output.size
    end
  end
end
