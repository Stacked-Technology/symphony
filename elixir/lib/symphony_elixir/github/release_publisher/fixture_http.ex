defmodule SymphonyElixir.GitHub.ReleasePublisher.FixtureHTTP do
  @moduledoc false

  @host "api.github.com"
  @api_version "2022-11-28"
  @max_json_bytes 262_144
  @max_json_depth 32

  @spec request({module(), function()}, :get | :post, String.t(), map() | nil, String.t(), integer()) ::
          {:ok, pos_integer(), term()} | {:error, term()}
  def request({http, connect}, method, path, body, token, deadline) do
    with {:ok, payload} <- encode(body),
         {:ok, timeout} <- remaining(deadline),
         {:ok, conn} <- open(connect, timeout) do
      try do
        exchange(http, conn, method, path, payload, token, deadline)
      after
        http.close(conn)
      end
    end
  end

  defp open(connect, timeout) do
    :https
    |> connect.(@host, 443,
      hostname: @host,
      protocols: [:http1],
      mode: :passive,
      transport_opts: [verify: :verify_peer, timeout: timeout]
    )
    |> http_result()
  end

  defp exchange(http, conn, method, path, payload, token, deadline) do
    headers = headers(token, payload)

    with {:ok, _timeout} <- remaining(deadline),
         :ok <- record_dispatch(method),
         {:ok, _timeout} <- remaining(deadline),
         {:ok, conn, ref} <- http.request(conn, verb(method), path, headers, payload) |> http_result() do
      receive_json(http, conn, ref, method, deadline, :status)
    end
  end

  defp http_result({:ok, _conn} = result), do: result
  defp http_result({:ok, _conn, _data} = result), do: result
  defp http_result(_), do: {:error, :http_unavailable}

  defp record_dispatch(:get), do: :ok

  defp record_dispatch(:post) do
    :telemetry.execute([:symphony_elixir, :github, :release_publisher, :post_attempt], %{count: 1}, %{})
  end

  defp verb(:get), do: "GET"
  defp verb(:post), do: "POST"

  defp headers(token, payload) do
    headers = [
      {"authorization", "Bearer " <> token},
      {"accept", "application/vnd.github+json"},
      {"accept-encoding", "identity"},
      {"cache-control", "no-store, no-cache"},
      {"x-github-api-version", @api_version},
      {"user-agent", "symphony-release-fixture"},
      {"connection", "close"}
    ]

    if payload, do: [{"content-type", "application/json"} | headers], else: headers
  end

  defp encode(nil), do: {:ok, nil}

  defp encode(body) do
    case Jason.encode(body) do
      {:ok, payload} when byte_size(payload) <= @max_json_bytes -> {:ok, payload}
      _ -> {:error, :invalid_request_json}
    end
  end

  defp receive_json(http, conn, ref, method, deadline, state) do
    with {:ok, timeout} <- remaining(deadline),
         {:ok, conn, responses} <- http.recv(conn, 0, timeout) |> http_result() do
      case frames(responses, ref, method, state) do
        {:more, next} -> receive_json(http, conn, ref, method, deadline, next)
        result -> result
      end
    end
  end

  defp frames([], _ref, _method, state), do: {:more, state}

  defp frames([{:status, ref, status} | rest], ref, method, :status) do
    case {method, status} do
      {:get, 200} -> frames(rest, ref, method, {:headers, status})
      {:post, 201} -> frames(rest, ref, method, {:headers, status})
      _ -> {:error, {:http_status, status}}
    end
  end

  defp frames([{:headers, ref, headers} | rest], ref, method, {:headers, status}) do
    with :ok <- validate_headers(headers) do
      frames(rest, ref, method, {:body, status, [], 0})
    end
  end

  defp frames([{:data, ref, bytes} | rest], ref, method, {:body, status, chunks, size}) do
    size = size + byte_size(bytes)

    if size <= @max_json_bytes do
      frames(rest, ref, method, {:body, status, [bytes | chunks], size})
    else
      {:error, :response_too_large}
    end
  end

  defp frames([{:done, ref}], ref, _method, {:body, status, chunks, _size}) do
    with {:ok, value} <- decode(Enum.reverse(chunks)), do: {:ok, status, value}
  end

  defp frames(_responses, _ref, _method, _state), do: {:error, :invalid_http_response}

  defp validate_headers(headers) do
    with [] <- header_values(headers, "link"),
         encoding when encoding in [[], ["identity"]] <- header_values(headers, "content-encoding"),
         [content_type] <- header_values(headers, "content-type"),
         media_type = content_type |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase(),
         true <- media_type in ["application/json", "application/vnd.github+json"] do
      :ok
    else
      _ -> {:error, :invalid_response_headers}
    end
  end

  defp header_values(headers, name), do: for({^name, value} <- headers, do: value)

  defp decode(chunks) do
    case Jason.decode(chunks, objects: :ordered_objects) do
      {:ok, value} when is_list(value) or is_struct(value, Jason.OrderedObject) -> {:ok, json_value(value, 0)}
      _ -> {:error, :invalid_response_json}
    end
  catch
    :invalid_response_json -> {:error, :invalid_response_json}
  end

  defp json_value(_value, depth) when depth > @max_json_depth, do: throw(:invalid_response_json)

  defp json_value(%Jason.OrderedObject{values: pairs}, depth) do
    Enum.reduce(pairs, %{}, fn {key, value}, acc ->
      if Map.has_key?(acc, key), do: throw(:invalid_response_json)
      Map.put(acc, key, json_value(value, depth + 1))
    end)
  end

  defp json_value(values, depth) when is_list(values), do: Enum.map(values, &json_value(&1, depth + 1))
  defp json_value(value, _depth), do: value

  defp remaining(deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      timeout when timeout > 0 -> {:ok, timeout}
      _ -> {:error, :deadline}
    end
  end
end
