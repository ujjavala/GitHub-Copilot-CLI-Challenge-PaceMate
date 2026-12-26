defmodule BackendWeb.SessionChannel do
  use BackendWeb, :channel
  alias Backend.Sessions

  require OpenTelemetry.Tracer, as: Tracer

  @impl true
  def join("session:user_session", _payload, socket) do
    {:ok, socket}
  end

  @impl true
  def handle_in("finished_speaking", %{"speech" => speech_text}, socket)
      when is_binary(speech_text) do
    Tracer.with_span "pacemate.channel.finished_speaking" do
      case Backend.AI.SpeechAnalysis.analyze_speech(speech_text) do
        {:ok, feedback} ->
          store_session(speech_text, feedback)

          Phoenix.PubSub.broadcast(
            Backend.PubSub,
            "dashboard:updates",
            {:new_session, feedback}
          )

          {:reply, {:ok, feedback}, socket}

        {:error, _reason} ->
          Tracer.set_attribute("pacemate.feedback.source", "channel_fallback")
          Tracer.set_attribute("pacemate.ai.fallback", true)

          feedback = fallback_feedback()
          {:reply, {:ok, feedback}, socket}
      end
    end
  end

  def handle_in("finished_speaking", _payload, socket) do
    Tracer.with_span "pacemate.channel.finished_speaking" do
      Tracer.set_attribute("pacemate.feedback.source", "channel_fallback")
      Tracer.set_attribute("pacemate.ai.fallback", true)
      {:reply, {:ok, fallback_feedback()}, socket}
    end
  end

  @impl true
  def handle_in("restart_session", _payload, socket) do
    {:reply, :ok, socket}
  end

  # Private helper to store session data
  defp store_session(speech_text, feedback) do
    Tracer.with_span "pacemate.session.persist" do
      metrics = feedback["metrics"]

      attrs = %{
        speech_text: speech_text,
        word_count: get_in(metrics, ["words"]) || 0,
        sentence_count: get_in(metrics, ["sentences"]) || 0,
        wpm: get_in(metrics, ["wpm"]) || 0,
        avg_sentence_length: get_in(metrics, ["avg_sentence_length"]) || 0.0,
        feedback_encouragement: feedback["encouragement"],
        feedback_pacing: feedback["pacing"],
        feedback_tips: parse_tips(feedback["tips"]),
        practiced_at: DateTime.utc_now()
      }

      case Sessions.create_session(attrs) do
        {:ok, _session} ->
          Tracer.set_attribute("pacemate.session.persisted", true)
          :ok

        {:error, _changeset} ->
          Tracer.set_attribute("pacemate.session.persisted", false)
          Tracer.set_attribute("error.type", "persistence_failed")
          Tracer.set_status(:error, "session_persistence_failed")
          :error
      end
    end
  end

  defp fallback_feedback do
    %{
      "encouragement" => Backend.Feedback.random_feedback(),
      "pacing" => "Keep practicing your pacing!",
      "tips" => "Take your time and speak clearly.",
      "metrics" => nil
    }
  end

  defp parse_tips(nil), do: []
  defp parse_tips(tips) when is_binary(tips), do: String.split(tips, "\n", trim: true)
  defp parse_tips(tips) when is_list(tips), do: tips
  defp parse_tips(_), do: []
end
