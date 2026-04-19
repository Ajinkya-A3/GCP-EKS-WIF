"""
examples/vertex_ai_voice.py
----------------------------
Example showing how to call Vertex AI and Cloud TTS/STT
from an EKS pod using WIF credentials.

The GOOGLE_APPLICATION_CREDENTIALS env var pointing to the
credential config JSON handles ALL auth automatically —
no code changes vs. a normal GCP service account flow.

Install deps:
  pip install google-cloud-aiplatform google-cloud-texttospeech google-cloud-speech
"""

import os
from google.cloud import texttospeech
from google.cloud import speech
from google.cloud import aiplatform


def synthesize_speech(text: str, output_file: str = "output.mp3") -> None:
    """Convert text to speech using Cloud TTS."""
    client = texttospeech.TextToSpeechClient()

    synthesis_input = texttospeech.SynthesisInput(text=text)
    voice = texttospeech.VoiceSelectionParams(
        language_code="en-US",
        ssml_gender=texttospeech.SsmlVoiceGender.NEUTRAL,
    )
    audio_config = texttospeech.AudioConfig(
        audio_encoding=texttospeech.AudioEncoding.MP3
    )

    response = client.synthesize_speech(
        input=synthesis_input, voice=voice, audio_config=audio_config
    )

    with open(output_file, "wb") as f:
        f.write(response.audio_content)

    print(f"Audio written to {output_file}")


def transcribe_audio(audio_file_gcs_uri: str) -> str:
    """Transcribe audio from a GCS URI using Cloud STT."""
    client = speech.SpeechClient()

    audio = speech.RecognitionAudio(uri=audio_file_gcs_uri)
    config = speech.RecognitionConfig(
        encoding=speech.RecognitionConfig.AudioEncoding.FLAC,
        sample_rate_hertz=16000,
        language_code="en-US",
    )

    response = client.recognize(config=config, audio=audio)
    return " ".join(result.alternatives[0].transcript for result in response.results)


def call_vertex_ai(project: str, location: str, endpoint_id: str, instances: list) -> dict:
    """Call a Vertex AI endpoint for predictions."""
    aiplatform.init(project=project, location=location)

    endpoint = aiplatform.Endpoint(endpoint_id)
    prediction = endpoint.predict(instances=instances)
    return prediction.predictions


if __name__ == "__main__":
    # Auth is automatic — reads GOOGLE_APPLICATION_CREDENTIALS
    # which points to the credential config JSON mounted in the pod
    print("Auth source:", os.environ.get("GOOGLE_APPLICATION_CREDENTIALS", "ADC default"))

    # Example: TTS
    synthesize_speech("Hello from EKS via Vertex AI Workload Identity Federation!")

    # Example: Vertex AI prediction
    project = os.environ.get("GOOGLE_CLOUD_PROJECT", "my-gcp-project")
    # predictions = call_vertex_ai(project, "us-central1", "your-endpoint-id", [{"input": "test"}])
    # print("Predictions:", predictions)
