defmodule SymphonyElixir.Jira.Client do
  @moduledoc """
  Thin JIRA REST API v3 client for polling candidate issues.
  """

  require Logger
  alias SymphonyElixir.{Config, Linear.Issue}

  @issue_page_size 50
  @max_error_body_log_bytes 1_000

  @jira_search_fields [
    "summary",
    "description",
    "priority",
    "status",
    "assignee",
    "labels",
    "issuelinks",
    "created",
    "updated"
  ]

  @spec fetch_candidate_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues do
    project_key = Config.linear_project_slug()

    cond do
      is_nil(Config.linear_api_token()) ->
        {:error, :missing_jira_api_token}

      is_nil(project_key) ->
        {:error, :missing_jira_project_slug}

      true ->
        with {:ok, assignee_filter} <- routing_assignee_filter() do
          jql = build_candidate_jql(project_key, Config.linear_active_states(), assignee_filter)
          do_fetch_page(jql, assignee_filter, nil, [])
        end
    end
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(state_names) when is_list(state_names) do
    normalized_states = Enum.map(state_names, &to_string/1) |> Enum.uniq()

    if normalized_states == [] do
      {:ok, []}
    else
      project_key = Config.linear_project_slug()

      cond do
        is_nil(Config.linear_api_token()) ->
          {:error, :missing_jira_api_token}

        is_nil(project_key) ->
          {:error, :missing_jira_project_slug}

        true ->
          jql = build_states_jql(project_key, normalized_states)
          do_fetch_page(jql, nil, nil, [])
      end
    end
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids) when is_list(issue_ids) do
    ids = Enum.uniq(issue_ids)

    case ids do
      [] ->
        {:ok, []}

      ids ->
        with {:ok, assignee_filter} <- routing_assignee_filter() do
          jql = build_keys_jql(ids)
          max_results = min(length(ids), @issue_page_size)
          do_fetch_no_pagination(jql, assignee_filter, max_results)
        end
    end
  end

  @spec post_comment(String.t(), map()) :: {:ok, term()} | {:error, term()}
  def post_comment(issue_id, adf_body) when is_binary(issue_id) and is_map(adf_body) do
    jira_request(:post, "/rest/api/3/issue/#{issue_id}/comment", %{"body" => adf_body})
  end

  @spec fetch_transitions(String.t()) :: {:ok, [map()]} | {:error, term()}
  def fetch_transitions(issue_id) when is_binary(issue_id) do
    case jira_request(:get, "/rest/api/3/issue/#{issue_id}/transitions", nil) do
      {:ok, %{"transitions" => transitions}} when is_list(transitions) ->
        {:ok, transitions}

      {:ok, _body} ->
        {:error, :jira_missing_transitions}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec post_transition(String.t(), String.t()) :: {:ok, term()} | {:error, term()}
  def post_transition(issue_id, transition_id)
      when is_binary(issue_id) and is_binary(transition_id) do
    jira_request(:post, "/rest/api/3/issue/#{issue_id}/transitions", %{
      "transition" => %{"id" => transition_id}
    })
  end

  @doc false
  @spec normalize_issue_for_test(map()) :: Issue.t() | nil
  def normalize_issue_for_test(issue) when is_map(issue) do
    normalize_issue(issue, nil)
  end

  @doc false
  @spec normalize_issue_for_test(map(), String.t() | nil) :: Issue.t() | nil
  def normalize_issue_for_test(issue, assignee) when is_map(issue) do
    assignee_filter =
      case assignee do
        value when is_binary(value) ->
          case build_assignee_filter(value) do
            {:ok, filter} -> filter
            {:error, _reason} -> nil
          end

        _ ->
          nil
      end

    normalize_issue(issue, assignee_filter)
  end

  @doc false
  @spec build_candidate_jql_for_test(String.t(), [String.t()], term()) :: String.t()
  def build_candidate_jql_for_test(project_key, state_names, assignee_filter) do
    build_candidate_jql(project_key, state_names, assignee_filter)
  end

  @doc false
  @spec build_states_jql_for_test(String.t(), [String.t()]) :: String.t()
  def build_states_jql_for_test(project_key, state_names) do
    build_states_jql(project_key, state_names)
  end

  @doc false
  @spec decode_search_pages_for_test([map()], term()) :: {:ok, [Issue.t()]} | {:error, term()}
  def decode_search_pages_for_test(pages, assignee_filter) do
    Enum.reduce_while(pages, {:ok, []}, fn page, {:ok, acc} ->
      case decode_search_response(page, assignee_filter) do
        {:ok, issues} -> {:cont, {:ok, acc ++ issues}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc false
  @spec jira_request_for_test(atom(), String.t(), map() | nil, function()) ::
          {:ok, term()} | {:error, term()}
  def jira_request_for_test(method, path, body, request_fun) do
    url = Config.linear_endpoint() <> path

    headers = [
      jira_auth_header(),
      {"Content-Type", "application/json"},
      {"Accept", "application/json"}
    ]

    result = request_fun.(method, url, headers: headers, json: body, connect_options: [timeout: 30_000])

    case result do
      {:ok, %{status: status, body: resp_body}} when status in [200, 201, 204] ->
        {:ok, resp_body}

      {:ok, %{status: status, body: resp_body}} ->
        Logger.error("JIRA API request failed status=#{status} path=#{path} body=#{summarize_error_body(resp_body)}")

        {:error, {:jira_api_status, status}}

      {:error, reason} ->
        Logger.error("JIRA API request failed path=#{path}: #{inspect(reason)}")
        {:error, {:jira_api_request, reason}}
    end
  end

  defp jira_auth_header do
    encoded = Base.encode64("#{Config.tracker_email()}:#{Config.linear_api_token()}")
    {"Authorization", "Basic #{encoded}"}
  end

  defp jira_request(method, path, body) do
    url = Config.linear_endpoint() <> path

    headers = [
      jira_auth_header(),
      {"Content-Type", "application/json"},
      {"Accept", "application/json"}
    ]

    result =
      case method do
        :post ->
          Req.post(url, headers: headers, json: body, connect_options: [timeout: 30_000])

        :get ->
          Req.get(url, headers: headers, connect_options: [timeout: 30_000])
      end

    case result do
      {:ok, %{status: status, body: resp_body}} when status in [200, 201, 204] ->
        {:ok, resp_body}

      {:ok, %{status: status, body: resp_body}} ->
        Logger.error("JIRA API request failed status=#{status} path=#{path} body=#{summarize_error_body(resp_body)}")

        {:error, {:jira_api_status, status}}

      {:error, reason} ->
        Logger.error("JIRA API request failed path=#{path}: #{inspect(reason)}")
        {:error, {:jira_api_request, reason}}
    end
  end

  defp build_candidate_jql(project_key, state_names, assignee_filter) do
    states_jql = Enum.map_join(state_names, ",", &~s("#{&1}"))
    base = "project = \"#{project_key}\" AND status in (#{states_jql})"

    case assignee_jql_clause(assignee_filter) do
      nil -> base
      clause -> base <> " AND " <> clause
    end
  end

  defp build_states_jql(project_key, state_names) do
    states_jql = Enum.map_join(state_names, ",", &~s("#{&1}"))
    "project = \"#{project_key}\" AND status in (#{states_jql})"
  end

  defp build_keys_jql(keys) do
    keys_jql = Enum.map_join(keys, ",", &~s("#{&1}"))
    "key in (#{keys_jql})"
  end

  defp assignee_jql_clause(nil), do: nil

  defp assignee_jql_clause(%{configured_assignee: "me"}) do
    "assignee = currentUser()"
  end

  defp assignee_jql_clause(%{match_values: match_values}) do
    case MapSet.to_list(match_values) do
      [account_id | _] -> ~s(assignee = "#{account_id}")
      [] -> nil
    end
  end

  defp do_fetch_page(jql, assignee_filter, next_page_token, acc_issues) do
    body =
      %{
        "jql" => jql,
        "maxResults" => @issue_page_size,
        "fields" => @jira_search_fields
      }
      |> maybe_put_next_page_token(next_page_token)

    with {:ok, resp_body} <- jira_request(:post, "/rest/api/3/search/jql", body),
         {:ok, issues} <- decode_search_response(resp_body, assignee_filter) do
      updated_acc = prepend_page_issues(issues, acc_issues)
      handle_page_result(jql, assignee_filter, resp_body, updated_acc)
    end
  end

  defp handle_page_result(jql, assignee_filter, resp_body, updated_acc) do
    case Map.get(resp_body, "nextPageToken") do
      token when is_binary(token) and token != "" ->
        do_fetch_page(jql, assignee_filter, token, updated_acc)

      _ ->
        {:ok, finalize_paginated_issues(updated_acc)}
    end
  end

  defp do_fetch_no_pagination(jql, assignee_filter, max_results) do
    body = %{
      "jql" => jql,
      "maxResults" => max_results,
      "fields" => @jira_search_fields
    }

    case jira_request(:post, "/rest/api/3/search/jql", body) do
      {:ok, resp_body} ->
        decode_search_response(resp_body, assignee_filter)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_put_next_page_token(body, nil), do: body
  defp maybe_put_next_page_token(body, token), do: Map.put(body, "nextPageToken", token)

  defp decode_search_response(%{"issues" => issues}, assignee_filter) when is_list(issues) do
    normalized =
      issues
      |> Enum.map(&normalize_issue(&1, assignee_filter))
      |> Enum.reject(&is_nil(&1))

    {:ok, normalized}
  end

  defp decode_search_response(%{"errorMessages" => errors}, _assignee_filter) do
    {:error, {:jira_api_errors, errors}}
  end

  defp decode_search_response(_unknown, _assignee_filter) do
    {:error, :jira_unknown_payload}
  end

  defp prepend_page_issues(issues, acc_issues) when is_list(issues) and is_list(acc_issues) do
    Enum.reverse(issues, acc_issues)
  end

  defp finalize_paginated_issues(acc_issues) when is_list(acc_issues), do: Enum.reverse(acc_issues)

  defp normalize_issue(issue, assignee_filter) when is_map(issue) do
    fields = Map.get(issue, "fields", %{})
    assignee = Map.get(fields, "assignee")

    %Issue{
      id: issue["id"],
      identifier: issue["key"],
      title: fields["summary"],
      description: extract_description(fields),
      priority: parse_priority(get_in(fields, ["priority", "id"])),
      state: get_in(fields, ["status", "name"]),
      branch_name: nil,
      url: Config.linear_endpoint() <> "/browse/" <> (issue["key"] || ""),
      assignee_id: get_in(fields, ["assignee", "accountId"]),
      blocked_by: extract_blockers(fields),
      labels: extract_labels(fields),
      assigned_to_worker: assigned_to_worker?(assignee, assignee_filter),
      created_at: parse_datetime(fields["created"]),
      updated_at: parse_datetime(fields["updated"])
    }
  end

  defp normalize_issue(_issue, _assignee_filter), do: nil

  defp extract_description(fields) when is_map(fields) do
    case Map.get(fields, "description") do
      nil ->
        nil

      %{"content" => content} when is_list(content) ->
        content
        |> extract_adf_text()
        |> case do
          "" -> nil
          text -> text
        end

      _ ->
        nil
    end
  end

  defp extract_adf_text(nodes) when is_list(nodes) do
    nodes
    |> Enum.map_join("", &extract_adf_node_text/1)
  end

  defp extract_adf_node_text(%{"type" => "text", "text" => text}) when is_binary(text), do: text

  defp extract_adf_node_text(%{"content" => content}) when is_list(content) do
    extract_adf_text(content)
  end

  defp extract_adf_node_text(_), do: ""

  defp extract_labels(fields) when is_map(fields) do
    fields
    |> Map.get("labels", [])
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.downcase/1)
  end

  defp extract_blockers(fields) when is_map(fields) do
    fields
    |> Map.get("issuelinks", [])
    |> List.wrap()
    |> Enum.flat_map(fn link ->
      type_name = get_in(link, ["type", "name"])
      inward = Map.get(link, "inwardIssue")

      if is_binary(type_name) and String.trim(type_name) == "Blocks" and is_map(inward) do
        [
          %{
            id: inward["id"],
            identifier: inward["key"],
            state: get_in(inward, ["fields", "status", "name"])
          }
        ]
      else
        []
      end
    end)
  end

  defp assigned_to_worker?(_assignee, nil), do: true

  defp assigned_to_worker?(%{} = assignee, %{match_values: match_values})
       when is_struct(match_values, MapSet) do
    assignee
    |> assignee_id()
    |> then(fn
      nil -> false
      id -> MapSet.member?(match_values, id)
    end)
  end

  defp assigned_to_worker?(_assignee, _assignee_filter), do: false

  defp assignee_id(%{} = assignee), do: normalize_assignee_match_value(assignee["accountId"])

  defp routing_assignee_filter do
    case Config.linear_assignee() do
      nil ->
        {:ok, nil}

      assignee ->
        build_assignee_filter(assignee)
    end
  end

  defp build_assignee_filter(assignee) when is_binary(assignee) do
    case normalize_assignee_match_value(assignee) do
      nil ->
        {:ok, nil}

      "me" ->
        resolve_viewer_assignee_filter()

      normalized ->
        {:ok, %{configured_assignee: assignee, match_values: MapSet.new([normalized])}}
    end
  end

  defp resolve_viewer_assignee_filter do
    case jira_request(:get, "/rest/api/3/myself", nil) do
      {:ok, %{"accountId" => account_id}} when is_binary(account_id) ->
        case normalize_assignee_match_value(account_id) do
          nil ->
            {:error, :missing_jira_viewer_identity}

          viewer_id ->
            {:ok, %{configured_assignee: "me", match_values: MapSet.new([viewer_id])}}
        end

      {:ok, _body} ->
        {:error, :missing_jira_viewer_identity}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_assignee_match_value(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_assignee_match_value(_value), do: nil

  defp parse_priority(priority) when is_integer(priority), do: priority

  defp parse_priority(priority) when is_binary(priority) do
    case Integer.parse(priority) do
      {int, _} -> int
      :error -> nil
    end
  end

  defp parse_priority(_priority), do: nil

  defp parse_datetime(nil), do: nil

  defp parse_datetime(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp summarize_error_body(body) when is_binary(body) do
    body
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> truncate_error_body()
    |> inspect()
  end

  defp summarize_error_body(body) do
    body
    |> inspect(limit: 20, printable_limit: @max_error_body_log_bytes)
    |> truncate_error_body()
  end

  defp truncate_error_body(body) when is_binary(body) do
    if byte_size(body) > @max_error_body_log_bytes do
      binary_part(body, 0, @max_error_body_log_bytes) <> "...<truncated>"
    else
      body
    end
  end
end
