# Entry point for every rules_elixir action:
#   erl ... -s elixir start_cli -extra run.exs <command> <spec.json>
RulesElixir.Driver.main(System.argv())
