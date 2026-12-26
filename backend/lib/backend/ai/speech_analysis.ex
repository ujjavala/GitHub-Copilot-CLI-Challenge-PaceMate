defmodule Backend.AI.SpeechAnalysis do
  @moduledoc """
  Analyzes speech patterns and provides AI-powered pacing and stutter tips.
  Uses Ollama for local LLM-based feedback generation.
  """

  require OpenTelemetry.Tracer, as: Tracer

  @safe_metric_names [
    "aobs.ai.requests",
    "aobs.ai.request.duration",
    "aobs.ai.tokens",
    "aobs.fallbacks",
    "aobs.operations",
    "aobs.operation.duration"
  ]
  @safe_metric_operations ["speech_analysis"]
  @safe_metric_statuses ["success", "error"]
  @safe_metric_fallbacks ["rule_based"]

  @doc false
  def before_send_metric(%Sentry.Metric{name: name, type: type, attributes: attributes} = metric)
      when name in @safe_metric_names and type in [:counter, :distribution] do
    safe_attributes = %{"app" => "pacemate"}

    safe_attributes =
      Enum.reduce(attributes, safe_attributes, fn
        {"operation", value}, acc when value in @safe_metric_operations ->
          Map.put(acc, "operation", value)

        {"provider", "ollama"}, acc ->
          Map.put(acc, "provider", "ollama")

        {"status", value}, acc when value in @safe_metric_statuses ->
          Map.put(acc, "status", value)

        {"token_type", value}, acc when value in ["input", "output"] ->
          Map.put(acc, "token_type", value)

        {"fallback_type", value}, acc when value in @safe_metric_fallbacks ->
          Map.put(acc, "fallback_type", value)

        {key, value}, acc
        when key in ["sentry.environment", "sentry.sdk.name", "sentry.sdk.version"] and
               is_binary(value) and byte_size(value) <= 64 ->
          Map.put(acc, key, value)

        _, acc ->
          acc
      end)

    %{metric | attributes: safe_attributes}
  end

  def before_send_metric(_metric), do: nil

  @doc """
  Analyze speech and generate personalized feedback.

  Accepts speech text and returns structured feedback including:
  - Pacing analysis (words per minute)
  - Stutter tips
  - Encouragement
  - Specific recommendations
  """
  @spec analyze_speech(String.t()) :: {:ok, map()} | {:error, String.t()}
  def analyze_speech(speech_text) when is_binary(speech_text) and byte_size(speech_text) > 0 do
    instrument_speech_analysis(fn ->
      Tracer.with_span "pacemate.speech_analysis" do
        metrics = parse_speech_metrics(speech_text)
        generate_ai_feedback(speech_text, metrics)
      end
    end)
  end

  def analyze_speech(_) do
    instrument_speech_analysis(fn ->
      Tracer.with_span "pacemate.speech_analysis" do
        Tracer.set_attribute("error.type", "invalid_input")
        Tracer.set_status(:error, "invalid_speech_input")
        {:error, "Invalid speech input"}
      end
    end)
  end

  defp instrument_speech_analysis(callback) do
    started_at = System.monotonic_time(:microsecond)

    try do
      result = callback.()
      status = if match?({:ok, _}, result), do: "success", else: "error"
      record_operation_metrics(status, (System.monotonic_time(:microsecond) - started_at) / 1_000)
      result
    rescue
      exception ->
        record_operation_metrics(
          "error",
          (System.monotonic_time(:microsecond) - started_at) / 1_000
        )

        reraise exception, __STACKTRACE__
    end
  end

  @spec parse_speech_metrics(String.t()) :: map()
  defp parse_speech_metrics(text) do
    words = String.split(text) |> length()
    sentences = count_sentences(text)
    avg_sentence_length = if sentences > 0, do: words / sentences, else: 0

    %{
      words: words,
      sentences: sentences,
      avg_sentence_length: avg_sentence_length,
      estimated_wpm: estimate_wpm(words),
      has_pauses: String.contains?(text, "...")
    }
  end

  @spec count_sentences(String.t()) :: non_neg_integer()
  defp count_sentences(text) do
    text
    |> String.split(~r/[.!?]+/)
    |> Enum.count(fn s -> String.trim(s) != "" end)
  end

  @spec estimate_wpm(non_neg_integer()) :: float()
  defp estimate_wpm(words) do
    # Typical speaking rate: 120-150 WPM for calm speech
    # We assume ~30 seconds of speaking for POC
    words / 30 * 60
  end

  @spec generate_ai_feedback(String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  defp generate_ai_feedback(speech_text, metrics) do
    case query_ollama(speech_text, metrics) do
      {:ok, ai_feedback} ->
        Tracer.set_attribute("pacemate.feedback.source", "ollama")
        Tracer.set_status(:ok)

        {:ok,
         %{
           "pacing" => format_pacing_feedback(metrics),
           "tips" => ai_feedback["tips"] || rule_based_tips(metrics),
           "encouragement" => ai_feedback["encouragement"],
           "metrics" => %{
             "words" => metrics.words,
             "sentences" => metrics.sentences,
             "avg_sentence_length" => Float.round(metrics.avg_sentence_length, 2),
             "estimated_wpm" => Float.round(metrics.estimated_wpm, 2)
           }
         }}

      {:error, _} ->
        # Fallback to rule-based feedback if AI unavailable
        record_fallback_metric()
        Tracer.set_attribute("pacemate.feedback.source", "rule_based")
        Tracer.set_attribute("pacemate.ai.fallback", true)
        Tracer.set_status(:ok)

        {:ok,
         %{
           "pacing" => format_pacing_feedback(metrics),
           "tips" => rule_based_tips(metrics),
           "encouragement" => Backend.Feedback.random_feedback(),
           "metrics" => %{
             "words" => metrics.words,
             "sentences" => metrics.sentences,
             "avg_sentence_length" => Float.round(metrics.avg_sentence_length, 2),
             "estimated_wpm" => Float.round(metrics.estimated_wpm, 2)
           }
         }}
    end
  end

  @spec query_ollama(String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  defp query_ollama(speech_text, metrics) do
    Tracer.with_span "text_completion phi3",
                     %{
                       kind: :client,
                       attributes: %{
                         "gen_ai.operation.name" => "text_completion",
                         "gen_ai.request.model" => "phi3",
                         "gen_ai.system" => "ollama"
                       }
                     } do
      started_at = System.monotonic_time(:microsecond)

      result =
        try do
          ollama_host = System.get_env("OLLAMA_HOST") || "http://localhost:11434"

          prompt = """
          You are an AI speech coach helping someone practice their speaking fluency. Analyze this speech and provide helpful, supportive feedback.

          Speech: "#{speech_text}"

          Metrics:
          - Words: #{metrics.words}
          - Sentences: #{metrics.sentences}
          - Avg words per sentence: #{Float.round(metrics.avg_sentence_length, 2)}
          - Estimated WPM: #{Float.round(metrics.estimated_wpm, 2)}

          Provide feedback using common fluency practice techniques. Focus on:
          - Gentle onset (starting sounds softly)
          - Light articulatory contact (reducing tension in lips, tongue, jaw)
          - Continuous airflow and breath support
          - Pausing and phrasing strategies
          - Rate control techniques

          Provide feedback in this exact format:
          TIPS: [2-3 specific practice techniques like gentle onset, light contact, easy onset, or pacing strategies]
          ENCOURAGEMENT: [brief, warm encouragement that acknowledges the effort of practicing]
          """

          case HTTPoison.post(
                 "#{ollama_host}/api/generate",
                 Jason.encode!(%{
                   model: "phi3",
                   prompt: prompt,
                   stream: false
                 }),
                 [{"Content-Type", "application/json"}],
                 recv_timeout: 2000,
                 timeout: 2000
               ) do
            {:ok, %HTTPoison.Response{status_code: status_code, body: body}}
            when status_code >= 200 and status_code < 300 ->
              case parse_ollama_response(body) do
                {:ok, feedback, attributes} ->
                  if map_size(attributes) > 0 do
                    Tracer.set_attributes(attributes)
                  end

                  record_reported_token_metrics(attributes)

                  Tracer.set_status(:ok)
                  {:ok, feedback}

                {:error, _reason} = error ->
                  mark_ollama_failure("invalid_response")
                  error
              end

            {:ok, %HTTPoison.Response{status_code: status_code}} ->
              error_type = http_error_type(status_code)
              mark_ollama_failure(error_type, status_code)
              {:error, "Ollama unavailable"}

            {:error, %HTTPoison.Error{reason: :timeout}} ->
              mark_ollama_failure("timeout")
              {:error, "Ollama unavailable"}

            {:error, _reason} ->
              mark_ollama_failure("request_error")
              {:error, "Ollama unavailable"}
          end
        rescue
          _ ->
            mark_ollama_failure("request_error")
            {:error, "Ollama connection failed"}
        end

      record_ai_request_metrics(
        if(match?({:ok, _}, result), do: "success", else: "error"),
        (System.monotonic_time(:microsecond) - started_at) / 1_000
      )

      result
    end
  end

  defp record_ai_request_metrics(status, duration_ms) do
    attributes = %{
      "app" => "pacemate",
      "operation" => "speech_analysis",
      "provider" => "ollama",
      "status" => status
    }

    safely_record_metrics(fn ->
      Sentry.Metrics.count("aobs.ai.requests", 1, attributes: attributes)

      Sentry.Metrics.distribution("aobs.ai.request.duration", max(duration_ms, 0),
        unit: "millisecond",
        attributes: attributes
      )
    end)
  end

  defp record_reported_token_metrics(attributes) do
    for {token_type, key} <- [
          {"input", "gen_ai.usage.input_tokens"},
          {"output", "gen_ai.usage.output_tokens"}
        ],
        token_count = Map.get(attributes, key),
        is_integer(token_count) and token_count >= 0 and token_count <= 1_000_000_000 do
      safely_record_metrics(fn ->
        Sentry.Metrics.count("aobs.ai.tokens", token_count,
          attributes: %{
            "app" => "pacemate",
            "operation" => "speech_analysis",
            "provider" => "ollama",
            "token_type" => token_type
          }
        )
      end)
    end
  end

  defp record_fallback_metric do
    safely_record_metrics(fn ->
      Sentry.Metrics.count("aobs.fallbacks", 1,
        attributes: %{
          "app" => "pacemate",
          "operation" => "speech_analysis",
          "fallback_type" => "rule_based"
        }
      )
    end)
  end

  defp record_operation_metrics(status, duration_ms) do
    safe_status = if status in @safe_metric_statuses, do: status, else: "error"

    attributes = %{
      "app" => "pacemate",
      "operation" => "speech_analysis",
      "status" => safe_status
    }

    safely_record_metrics(fn ->
      Sentry.Metrics.count("aobs.operations", 1, attributes: attributes)

      Sentry.Metrics.distribution("aobs.operation.duration", max(duration_ms, 0),
        unit: "millisecond",
        attributes: attributes
      )
    end)
  end

  defp safely_record_metrics(callback) do
    callback.()
  rescue
    _ -> :ok
  end

  defp mark_ollama_failure(error_type, status_code \\ nil) do
    Tracer.set_attribute("error.type", error_type)

    if is_integer(status_code) do
      Tracer.set_attribute("http.response.status_code", status_code)
    end

    Tracer.set_status(:error, error_type)
  end

  defp http_error_type(status_code) when status_code in 400..499, do: "http_4xx"
  defp http_error_type(status_code) when status_code in 500..599, do: "http_5xx"
  defp http_error_type(_status_code), do: "unexpected_http_status"

  @spec parse_ollama_response(String.t()) :: {:ok, map(), map()} | {:error, String.t()}
  defp parse_ollama_response(body) do
    case Jason.decode(body) do
      {:ok, %{"response" => response} = payload} when is_binary(response) ->
        case extract_feedback_from_response(response) do
          {:ok, feedback} ->
            {:ok, feedback, ollama_response_attributes(payload)}

          {:error, _reason} = error ->
            error
        end

      {:ok, _payload} ->
        {:error, "Failed to parse Ollama response"}

      {:error, _} ->
        {:error, "Failed to parse Ollama response"}
    end
  rescue
    _ -> {:error, "Error processing Ollama response"}
  end

  defp ollama_response_attributes(payload) do
    [
      {"prompt_eval_count", "gen_ai.usage.input_tokens"},
      {"eval_count", "gen_ai.usage.output_tokens"},
      {"total_duration", "ollama.total_duration_ns"},
      {"load_duration", "ollama.load_duration_ns"},
      {"prompt_eval_duration", "ollama.prompt_eval_duration_ns"},
      {"eval_duration", "ollama.eval_duration_ns"}
    ]
    |> Enum.reduce(%{}, fn {response_key, attribute_key}, attributes ->
      case Map.get(payload, response_key) do
        value when is_integer(value) and value >= 0 ->
          Map.put(attributes, attribute_key, value)

        _ ->
          attributes
      end
    end)
  end

  @spec extract_feedback_from_response(String.t()) :: {:ok, map()} | {:error, String.t()}
  defp extract_feedback_from_response(response) do
    case Regex.scan(~r/TIPS:\s*(.*?)\n/s, response) do
      [[_, tips]] ->
        encouragement =
          case Regex.scan(~r/ENCOURAGEMENT:\s*(.*?)$/s, response) do
            [[_, enc]] -> String.trim(enc)
            _ -> "You're doing great!"
          end

        {:ok,
         %{
           "tips" => String.trim(tips),
           "encouragement" => encouragement
         }}

      _ ->
        {:error, "Could not parse Ollama response"}
    end
  end

  @spec format_pacing_feedback(map()) :: String.t()
  defp format_pacing_feedback(%{estimated_wpm: wpm, avg_sentence_length: avg_len} = metrics) do
    pacing =
      cond do
        wpm < 80 -> "You're speaking quite slowly - consider picking up pace slightly."
        wpm > 160 -> "You're speaking quickly - try slowing down and adding more pauses."
        true -> "Your pacing is good - try to maintain this steady rhythm."
      end

    sentence_feedback =
      cond do
        avg_len > 15 -> " Your sentences are long - consider breaking them into shorter phrases."
        avg_len < 5 -> " Your sentences are short - this is great for clarity."
        true -> " Your sentence length is balanced."
      end

    pause_advice =
      if metrics.has_pauses,
        do: " Great job including pauses!",
        else: " Consider adding pauses between thoughts."

    pacing <> sentence_feedback <> pause_advice
  end

  @spec rule_based_tips(map()) :: String.t()
  defp rule_based_tips(%{estimated_wpm: wpm, sentences: sentences}) do
    tips = []

    tips =
      if wpm > 150,
        do:
          tips ++
            [
              "Practice gentle onset - start each phrase with soft, easy sounds",
              "Use light articulatory contact to reduce tension"
            ],
        else: tips

    tips =
      if wpm < 80,
        do:
          tips ++
            [
              "Focus on continuous airflow while speaking",
              "Try smooth, connected speech with easy transitions"
            ],
        else: tips

    tips =
      if sentences < 2,
        do: tips ++ ["Use natural pausing between phrases to support your breath"],
        else: tips

    tips =
      if Enum.empty?(tips),
        do: [
          "Maintain light articulatory contact",
          "Continue using gentle onset techniques",
          "Your fluency control is working well"
        ],
        else: tips

    (tips |> Enum.join(". ")) <> "."
  end
end
