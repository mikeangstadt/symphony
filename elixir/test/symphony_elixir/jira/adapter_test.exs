defmodule SymphonyElixir.Jira.AdapterTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Jira.Adapter
  alias SymphonyElixir.Linear.Issue

  defmodule MockJiraClient do
    def fetch_candidate_issues do
      {:ok, [%Issue{id: "1", identifier: "PROJ-1", title: "Mock issue", state: "Todo"}]}
    end

    def fetch_issues_by_states(state_names) do
      issues =
        Enum.map(state_names, fn state ->
          %Issue{id: state, identifier: "PROJ-#{state}", title: "Issue #{state}", state: state}
        end)

      {:ok, issues}
    end

    def fetch_issue_states_by_ids(issue_ids) do
      issues =
        Enum.map(issue_ids, fn id ->
          %Issue{id: id, identifier: "PROJ-#{id}", state: "In Progress"}
        end)

      {:ok, issues}
    end

    def post_comment(_issue_id, adf_body) do
      send(self(), {:post_comment_called, adf_body})
      {:ok, %{"id" => "comment-1"}}
    end

    def fetch_transitions(issue_id) do
      send(self(), {:fetch_transitions_called, issue_id})

      {:ok,
       [
         %{"id" => "11", "name" => "To Do"},
         %{"id" => "21", "name" => "In Progress"},
         %{"id" => "31", "name" => "Done"}
       ]}
    end

    def post_transition(issue_id, transition_id) do
      send(self(), {:post_transition_called, issue_id, transition_id})
      {:ok, ""}
    end
  end

  setup do
    Application.put_env(:symphony_elixir, :jira_client_module, MockJiraClient)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :jira_client_module)
    end)

    :ok
  end

  test "fetch_candidate_issues/0 delegates to client module" do
    assert {:ok, issues} = Adapter.fetch_candidate_issues()
    assert [%Issue{identifier: "PROJ-1"}] = issues
  end

  test "fetch_issues_by_states/1 delegates to client module" do
    assert {:ok, issues} = Adapter.fetch_issues_by_states(["Todo", "In Progress"])
    assert length(issues) == 2
    identifiers = Enum.map(issues, & &1.identifier)
    assert "PROJ-Todo" in identifiers
    assert "PROJ-In Progress" in identifiers
  end

  test "fetch_issue_states_by_ids/1 delegates to client module" do
    assert {:ok, issues} = Adapter.fetch_issue_states_by_ids(["10001", "10002"])
    assert length(issues) == 2
    ids = Enum.map(issues, & &1.id)
    assert "10001" in ids
    assert "10002" in ids
  end

  test "create_comment/2 sends ADF body wrapping the plain text in a paragraph" do
    assert :ok = Adapter.create_comment("PROJ-1", "Hello from Symphony")

    assert_received {:post_comment_called, adf_body}

    assert adf_body["type"] == "doc"
    assert adf_body["version"] == 1
    assert [paragraph] = adf_body["content"]
    assert paragraph["type"] == "paragraph"
    assert [text_node] = paragraph["content"]
    assert text_node["type"] == "text"
    assert text_node["text"] == "Hello from Symphony"
  end

  test "update_issue_state/2 resolves transition by name and posts it" do
    assert :ok = Adapter.update_issue_state("PROJ-1", "Done")

    assert_received {:fetch_transitions_called, "PROJ-1"}
    assert_received {:post_transition_called, "PROJ-1", "31"}
  end

  test "update_issue_state/2 is case-insensitive for state name matching" do
    assert :ok = Adapter.update_issue_state("PROJ-1", "in progress")

    assert_received {:post_transition_called, "PROJ-1", "21"}
  end

  test "update_issue_state/2 returns {:error, :jira_transition_not_found} for unknown state" do
    assert {:error, :jira_transition_not_found} =
             Adapter.update_issue_state("PROJ-1", "Nonexistent State")

    assert_received {:fetch_transitions_called, "PROJ-1"}
    refute_received {:post_transition_called, _, _}
  end
end
