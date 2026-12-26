defmodule Backend.AI.SpeechAnalysisTelemetryTest do
  use BackendWeb.ChannelCase, async: false

  @transcript_sentinel "PACEMATE_PRIVATE_TRANSCRIPT_SENTINEL"
  @output_sentinel "PACEMATE_PRIVATE_MODEL_OUTPUT_SENTINEL"

  setup do
    sentry =
      Sentry.Test.setup_sentry(
        collect_envelopes: true,
        traces_sample_rate: 1.0
      )

    ollama_bypass = Bypass.open()
    original_ollama_host = System.get_env("OLLAMA_HOST")
    System.put_env("OLLAMA_HOST", "http://127.0.0.1:#{ollama_bypass.port}")

    on_exit(fn ->
      if is_nil(original_ollama_host) do
        System.delete_env("OLLAMA_HOST")
      else
        System.put_env("OLLAMA_HOST", original_ollama_host)
      end
    end)

    {:ok,
     ollama_bypass: ollama_bypass,
     sentry_ref: sentry.ref,
     sentry_processor: sentry.telemetry_processor}
  end

  test "records provider usage without recording speech or model content", context do
    stub_ollama(context.ollama_bypass, 200, %{
      "model" => "phi3",
      "response" => "TIPS: practice a gentle start\nENCOURAGEMENT: #{@output_sentinel}",
      "prompt_eval_count" => 19,
      "eval_count" => 8
    })

    assert {:ok, feedback} =
             Backend.AI.SpeechAnalysis.analyze_speech(@transcript_sentinel)

    assert feedback["encouragement"] == @output_sentinel
    assert_receive {:ollama_request, request_body}
    assert request_body =~ @transcript_sentinel

    transaction = collect_transaction(context.sentry_ref)
    model_span = model_span(transaction)
    serialized_trace = Jason.encode!(transaction)

    assert transaction["transaction"] == "pacemate.speech_analysis"
    assert model_span["data"]["gen_ai.system"] == "ollama"
    assert model_span["data"]["gen_ai.request.model"] == "phi3"
    assert model_span["data"]["gen_ai.usage.input_tokens"] == 19
    assert model_span["data"]["gen_ai.usage.output_tokens"] == 8
    assert :ok = Sentry.TelemetryProcessor.flush(context.sentry_processor, 2_000)
    sentry_metrics = Sentry.Test.pop_sentry_metrics()
    assert Enum.any?(sentry_metrics, &(&1.name == "aobs.ai.requests"))
    assert Enum.any?(sentry_metrics, &(&1.name == "aobs.ai.request.duration"))

    assert Enum.any?(
             sentry_metrics,
             &(&1.name == "aobs.ai.tokens" and &1.value == 19 and
                 &1.attributes["token_type"] == "input")
           )

    assert Enum.any?(
             sentry_metrics,
             &(&1.name == "aobs.ai.tokens" and &1.value == 8 and
                 &1.attributes["token_type"] == "output")
           )

    refute serialized_trace =~ @transcript_sentinel
    refute serialized_trace =~ @output_sentinel
    refute serialized_trace =~ "gen_ai.prompt"
    refute serialized_trace =~ "gen_ai.completion"
  end

  test "does not estimate or add usage when Ollama omits counts", context do
    stub_ollama(context.ollama_bypass, 200, %{
      "model" => "phi3",
      "response" => "TIPS: pause between phrases\nENCOURAGEMENT: Keep practicing."
    })

    assert {:ok, _feedback} = Backend.AI.SpeechAnalysis.analyze_speech("A synthetic sample.")
    assert_receive {:ollama_request, _request_body}

    transaction = collect_transaction(context.sentry_ref)
    model_span_data = model_span(transaction)["data"]
    assert :ok = Sentry.TelemetryProcessor.flush(context.sentry_processor, 2_000)
    sentry_metrics = Sentry.Test.pop_sentry_metrics()

    refute Map.has_key?(model_span_data, "gen_ai.usage.input_tokens")
    refute Map.has_key?(model_span_data, "gen_ai.usage.output_tokens")
    refute Enum.any?(sentry_metrics, &(&1.name == "aobs.ai.tokens"))
  end

  test "marks provider failure and records the rule-based fallback without response content",
       context do
    stub_ollama(context.ollama_bypass, 503, %{
      "error" => @output_sentinel
    })

    assert {:ok, feedback} = Backend.AI.SpeechAnalysis.analyze_speech("A synthetic sample.")
    assert is_binary(feedback["tips"])
    assert_receive {:ollama_request, _request_body}

    transaction = collect_transaction(context.sentry_ref)
    model_span = model_span(transaction)
    root_data = transaction["contexts"]["trace"]["data"]
    serialized_trace = Jason.encode!(transaction)

    assert model_span["data"]["error.type"] == "http_5xx"
    assert model_span["data"]["http.response.status_code"] == 503
    assert model_span["status"] == "unavailable"
    assert root_data["pacemate.feedback.source"] == "rule_based"
    assert root_data["pacemate.ai.fallback"] == true
    assert :ok = Sentry.TelemetryProcessor.flush(context.sentry_processor, 2_000)
    sentry_metrics = Sentry.Test.pop_sentry_metrics()

    assert Enum.any?(
             sentry_metrics,
             &(&1.name == "aobs.fallbacks" and &1.attributes["fallback_type"] == "rule_based")
           )

    assert Enum.any?(
             sentry_metrics,
             &(&1.name == "aobs.ai.requests" and &1.attributes["status"] == "error")
           )

    assert Enum.any?(
             sentry_metrics,
             &(&1.name == "aobs.operations" and &1.attributes["status"] == "success")
           )

    assert Enum.any?(
             sentry_metrics,
             &(&1.name == "aobs.operation.duration" and &1.unit == "millisecond")
           )

    refute serialized_trace =~ @output_sentinel
  end

  test "records an operation error for invalid speech input", context do
    assert {:error, "Invalid speech input"} = Backend.AI.SpeechAnalysis.analyze_speech(nil)
    assert :ok = Sentry.TelemetryProcessor.flush(context.sentry_processor, 2_000)

    sentry_metrics = Sentry.Test.pop_sentry_metrics()

    assert Enum.any?(sentry_metrics, fn metric ->
             metric.name == "aobs.operations" and
               metric.attributes["operation"] == "speech_analysis" and
               metric.attributes["status"] == "error"
           end)

    assert Enum.any?(sentry_metrics, fn metric ->
             metric.name == "aobs.operation.duration" and
               metric.attributes["status"] == "error" and
               metric.unit == "millisecond"
           end)
  end

  test "metric filter accepts only fixed names and safe low-cardinality attributes" do
    metric = %Sentry.Metric{
      type: :counter,
      name: "aobs.ai.tokens",
      value: 19,
      timestamp: 1.0,
      attributes: %{
        "app" => "attacker-controlled",
        "operation" => "speech_analysis",
        "provider" => "ollama",
        "token_type" => "input",
        "user.id" => "PRIVATE_USER_SENTINEL"
      }
    }

    redacted = Backend.AI.SpeechAnalysis.before_send_metric(metric)

    assert redacted.attributes == %{
             "app" => "pacemate",
             "operation" => "speech_analysis",
             "provider" => "ollama",
             "token_type" => "input"
           }

    operation_metric = %Sentry.Metric{
      metric
      | type: :distribution,
        name: "aobs.operation.duration",
        value: 3.5,
        unit: "millisecond",
        attributes: %{
          "app" => "pacemate",
          "operation" => "speech_analysis",
          "status" => "success",
          "user.id" => "PRIVATE_USER_SENTINEL"
        }
    }

    safe_operation_metric = Backend.AI.SpeechAnalysis.before_send_metric(operation_metric)

    assert safe_operation_metric.unit == "millisecond"

    assert safe_operation_metric.attributes == %{
             "app" => "pacemate",
             "operation" => "speech_analysis",
             "status" => "success"
           }

    assert Backend.AI.SpeechAnalysis.before_send_metric(%{metric | name: "unapproved.metric"}) ==
             nil
  end

  test "traces the channel workflow without including transcript or feedback", context do
    stub_ollama(context.ollama_bypass, 200, %{
      "response" => "TIPS: pause gently\nENCOURAGEMENT: Keep practicing."
    })

    socket = socket(BackendWeb.UserSocket, "synthetic-user", %{})

    assert {:reply, {:ok, _feedback}, ^socket} =
             BackendWeb.SessionChannel.handle_in(
               "finished_speaking",
               %{"speech" => @transcript_sentinel},
               socket
             )

    assert_receive {:ollama_request, _request_body}
    transaction = collect_transaction(context.sentry_ref)
    descriptions = Enum.map(transaction["spans"], & &1["description"])
    serialized_trace = Jason.encode!(transaction)

    assert transaction["transaction"] == "pacemate.channel.finished_speaking"
    assert "pacemate.speech_analysis" in descriptions
    assert "text_completion phi3" in descriptions
    assert "pacemate.session.persist" in descriptions
    refute serialized_trace =~ @transcript_sentinel
    refute serialized_trace =~ @output_sentinel
  end

  defp stub_ollama(bypass, status, response_payload) do
    test_pid = self()

    Bypass.stub(bypass, "POST", "/api/generate", fn conn ->
      {:ok, request_body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:ollama_request, request_body})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(status, Jason.encode!(response_payload))
    end)
  end

  defp collect_transaction(ref) do
    [transaction] = Sentry.Test.collect_sentry_transactions(ref, 1, timeout: 5_000)
    transaction
  end

  defp model_span(transaction) do
    Enum.find(transaction["spans"], &(&1["description"] == "text_completion phi3"))
  end
end
