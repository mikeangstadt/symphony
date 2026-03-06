defmodule SymphonyElixir.Jira.Adapter do
  @moduledoc """
  JIRA-backed tracker adapter.
  """

  @behaviour SymphonyElixir.Tracker

  alias SymphonyElixir.Jira.Client

  @spec fetch_candidate_issues() :: {:ok, [term()]} | {:error, term()}
  def fetch_candidate_issues, do: client_module().fetch_candidate_issues()

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [term()]} | {:error, term()}
  def fetch_issues_by_states(states), do: client_module().fetch_issues_by_states(states)

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [term()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids), do: client_module().fetch_issue_states_by_ids(issue_ids)

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) when is_binary(issue_id) and is_binary(body) do
    adf_body = %{
      "type" => "doc",
      "version" => 1,
      "content" => [
        %{
          "type" => "paragraph",
          "content" => [
            %{"type" => "text", "text" => body}
          ]
        }
      ]
    }

    case client_module().post_comment(issue_id, adf_body) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name)
      when is_binary(issue_id) and is_binary(state_name) do
    with {:ok, transitions} <- client_module().fetch_transitions(issue_id),
         {:ok, transition_id} <- find_transition(transitions, state_name),
         {:ok, _} <- client_module().post_transition(issue_id, transition_id) do
      :ok
    else
      {:error, :jira_transition_not_found} -> {:error, :jira_transition_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp client_module do
    Application.get_env(:symphony_elixir, :jira_client_module, Client)
  end

  defp find_transition(transitions, state_name) do
    normalized = String.downcase(state_name)

    case Enum.find(transitions, fn t -> String.downcase(t["name"] || "") == normalized end) do
      %{"id" => id} when is_binary(id) -> {:ok, id}
      _ -> {:error, :jira_transition_not_found}
    end
  end
end
