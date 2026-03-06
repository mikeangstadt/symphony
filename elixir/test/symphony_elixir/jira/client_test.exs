defmodule SymphonyElixir.Jira.ClientTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Jira.Client, as: JiraClient
  alias SymphonyElixir.Linear.Issue

  @jira_endpoint "https://jira.example.com"

  @fixture_jira_issue %{
    "id" => "10001",
    "key" => "PROJ-42",
    "fields" => %{
      "summary" => "Fix the login bug",
      "description" => %{
        "content" => [
          %{
            "type" => "paragraph",
            "content" => [
              %{"type" => "text", "text" => "Users cannot log in when SSO is enabled."}
            ]
          }
        ]
      },
      "priority" => %{"id" => "2"},
      "status" => %{"name" => "In Progress"},
      "assignee" => %{"accountId" => "abc123"},
      "labels" => ["backend", "Auth"],
      "issuelinks" => [
        %{
          "type" => %{"name" => "Blocks"},
          "inwardIssue" => %{
            "id" => "10000",
            "key" => "PROJ-41",
            "fields" => %{"status" => %{"name" => "Todo"}}
          }
        },
        %{
          "type" => %{"name" => "Relates"},
          "inwardIssue" => %{
            "id" => "10002",
            "key" => "PROJ-43",
            "fields" => %{"status" => %{"name" => "Done"}}
          }
        }
      ],
      "created" => "2026-01-01T10:00:00.000+00:00",
      "updated" => "2026-02-15T12:30:00.000+00:00"
    }
  }

  defp jira_workflow_overrides(extra \\ []) do
    Keyword.merge(
      [
        tracker_kind: "jira",
        tracker_endpoint: @jira_endpoint,
        tracker_api_token: "jira-token",
        tracker_project_slug: "PROJ",
        tracker_email: "agent@example.com"
      ],
      extra
    )
  end

  test "normalize_issue_for_test/1 maps all Issue struct fields from JIRA API response" do
    write_workflow_file!(Workflow.workflow_file_path(), jira_workflow_overrides())

    issue = JiraClient.normalize_issue_for_test(@fixture_jira_issue)

    assert %Issue{} = issue
    assert issue.id == "10001"
    assert issue.identifier == "PROJ-42"
    assert issue.title == "Fix the login bug"
    assert issue.description == "Users cannot log in when SSO is enabled."
    assert issue.priority == 2
    assert issue.state == "In Progress"
    assert issue.branch_name == nil
    assert issue.url == "#{@jira_endpoint}/browse/PROJ-42"
    assert issue.assignee_id == "abc123"
    assert issue.labels == ["backend", "auth"]
    assert issue.assigned_to_worker == true

    assert issue.blocked_by == [
             %{id: "10000", identifier: "PROJ-41", state: "Todo"}
           ]

    assert %DateTime{} = issue.created_at
    assert %DateTime{} = issue.updated_at
  end

  test "normalize_issue_for_test/2 marks issue as assigned to worker when assignee matches" do
    write_workflow_file!(Workflow.workflow_file_path(), jira_workflow_overrides())

    issue = JiraClient.normalize_issue_for_test(@fixture_jira_issue, "abc123")

    assert issue.assigned_to_worker == true
    assert issue.assignee_id == "abc123"
  end

  test "normalize_issue_for_test/2 marks issue as not assigned to worker when assignee differs" do
    write_workflow_file!(Workflow.workflow_file_path(), jira_workflow_overrides())

    issue = JiraClient.normalize_issue_for_test(@fixture_jira_issue, "other-user")

    refute issue.assigned_to_worker
  end

  test "normalize_issue_for_test/1 handles nil description" do
    write_workflow_file!(Workflow.workflow_file_path(), jira_workflow_overrides())

    raw = put_in(@fixture_jira_issue, ["fields", "description"], nil)
    issue = JiraClient.normalize_issue_for_test(raw)

    assert issue.description == nil
  end

  test "normalize_issue_for_test/1 only includes Blocks-type issue links as blockers" do
    write_workflow_file!(Workflow.workflow_file_path(), jira_workflow_overrides())

    issue = JiraClient.normalize_issue_for_test(@fixture_jira_issue)

    assert length(issue.blocked_by) == 1
    assert hd(issue.blocked_by).identifier == "PROJ-41"
  end

  test "build_candidate_jql_for_test constructs correct JQL with project and active states" do
    write_workflow_file!(
      Workflow.workflow_file_path(),
      jira_workflow_overrides(
        tracker_project_slug: "MYPROJECT",
        tracker_active_states: ["Todo", "In Progress"]
      )
    )

    jql = JiraClient.build_candidate_jql_for_test("MYPROJECT", ["Todo", "In Progress"], nil)

    assert jql =~ ~s(project = "MYPROJECT")
    assert jql =~ ~s(status in )
    assert jql =~ ~s("Todo")
    assert jql =~ ~s("In Progress")
  end

  test "build_states_jql_for_test constructs correct JQL for given state names" do
    write_workflow_file!(Workflow.workflow_file_path(), jira_workflow_overrides())

    jql = JiraClient.build_states_jql_for_test("MYPROJECT", ["Closed", "Done"])

    assert jql =~ ~s(project = "MYPROJECT")
    assert jql =~ ~s("Closed")
    assert jql =~ ~s("Done")
  end

  test "error handling: 403 response returns {:error, {:jira_api_status, 403}}" do
    write_workflow_file!(Workflow.workflow_file_path(), jira_workflow_overrides())

    log =
      capture_log(fn ->
        assert {:error, {:jira_api_status, 403}} =
                 JiraClient.jira_request_for_test(:get, "/rest/api/3/myself", nil, fn _method, _url, _opts ->
                   {:ok, %{status: 403, body: "Forbidden"}}
                 end)
      end)

    assert log =~ "JIRA API request failed status=403"
  end

  test "pagination: decode_search_pages_for_test assembles issues from multiple pages in order" do
    write_workflow_file!(Workflow.workflow_file_path(), jira_workflow_overrides())

    page1_issues = [
      %{
        "id" => "1",
        "key" => "PROJ-1",
        "fields" => %{
          "summary" => "First",
          "description" => nil,
          "priority" => nil,
          "status" => %{"name" => "Todo"},
          "assignee" => nil,
          "labels" => [],
          "issuelinks" => [],
          "created" => nil,
          "updated" => nil
        }
      }
    ]

    page2_issues = [
      %{
        "id" => "2",
        "key" => "PROJ-2",
        "fields" => %{
          "summary" => "Second",
          "description" => nil,
          "priority" => nil,
          "status" => %{"name" => "In Progress"},
          "assignee" => nil,
          "labels" => [],
          "issuelinks" => [],
          "created" => nil,
          "updated" => nil
        }
      }
    ]

    page1_response = %{"issues" => page1_issues}
    page2_response = %{"issues" => page2_issues}

    result = JiraClient.decode_search_pages_for_test([page1_response, page2_response], nil)

    assert {:ok, issues} = result
    assert length(issues) == 2
    assert Enum.at(issues, 0).identifier == "PROJ-1"
    assert Enum.at(issues, 1).identifier == "PROJ-2"
  end
end
