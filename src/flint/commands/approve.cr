require "./deploy"

module Flint::Commands
  class Approve < HostCommand
    def name : String
      "approve"
    end

    def summary : String
      "Let a plan that an agent proposed be deployed"
    end

    def arguments : String
      "[ID]"
    end

    def arity : Range(Int32, Int32)
      0..1
    end

    def notes : String
      <<-TEXT
        Shows the plan and asks. Without an ID it is the newest that nobody decided on. The approval is for this plan as it is,
        for one deploy, within an hour. It needs a person at a terminal: there is no option that answers for them.
        TEXT
    end

    def work : Nil
      proposals = Proposals.new(dir)
      id = positional.first? || proposals.waiting.first? || raise Error.new("No plan waits for an approval")
      plan = proposals.find(id)
      raise Error.new("#{id} is a plan for #{plan.config.service}, and #{@config_path} is #{config.service}") unless plan.config.service == config.service
      # What is decided on is shown, also when the answer goes to a program.
      PlanView.new(plan, Steps.for(context(plan))).print(stderr, false)
      question = "Let #{plan.config.service} #{id} be deployed, planned by #{plan.by}?"
      answer = ask.call(question)
      raise UsageError.new("#{question} Only a person at a terminal can say so") unless answer
      raise Error.new("Not approved") unless answer.strip.downcase.in?("y", "yes")
      proposals.approve(plan, Planner.who)
      return stdout.puts({ok: true, approved: id}.to_json) if json?
      stdout.puts "Approved. `flint deploy --approved #{id}` deploys it, once, within an hour"
    end
  end
end
