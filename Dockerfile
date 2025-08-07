# syntax=docker/dockerfile:1.4

# ---- Builder Stage ----
# Use the -devel image for building, which includes build-essentials.
FROM pytorch/pytorch:2.7.0-cuda12.6-cudnn9-devel AS builder

# Install build-time system dependencies (git for cloning).
RUN apt-get update && \
    apt-get install -y --no-install-recommends git && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app

# Clone only the latest commit to reduce layer size.
RUN git clone --depth 1 https://github.com/SwordFaith/RAVine.git .

# Fix problematic dependencies and script lines in a single layer.
RUN sed -i \
    -e 's/^xformers==.*/xformers/' \
    -e '/^faiss-cpu/d' \
    -e '/^faiss-gpu/d' \
    requirements_agent.txt && \
    sed -i \
    -e '/^export JAVA_HOME/d' \
    -e '/^export CLASSPATH/d' \
    -e '/^export PATH/d' \
    -e '/^export JVM_PATH/d' \
    scripts/evaluation/run_log.sh

# Install Python dependencies into a virtual environment for clean separation.
ENV VENV_PATH=/app/venv
RUN python3 -m venv ${VENV_PATH}
ENV PATH="${VENV_PATH}/bin:${PATH}"

# Install dependencies from the modified requirements file.
RUN pip install --no-cache-dir -r requirements_agent.txt

# Download NLTK data.
RUN python -m nltk.downloader punkt

# Download all datasets and logs into a single layer to improve caching.
# The `if` condition correctly handles an optional Hugging Face token.
RUN --mount=type=secret,id=hf_token \
    if [ -f /run/secrets/hf_token ]; then huggingface-cli login --token "$(cat /run/secrets/hf_token)"; fi && \
    huggingface-cli download sapphirex/RAVine-nuggets --repo-type dataset --local-dir /data/RAVine-nuggets && \
    huggingface-cli download sapphirex/RAVine-qrels --repo-type dataset --local-dir /data/RAVine-qrels && \
    huggingface-cli download sapphirex/RAVine-mapper --repo-type dataset --local-dir /data/RAVine-mapper && \
    huggingface-cli download sapphirex/RAVine-logs --repo-type dataset --local-dir /data/RAVine-logs


# ---- Final Stage ----
# Use the smaller -runtime image for the final artifact.
FROM pytorch/pytorch:2.7.0-cuda12.6-cudnn9-runtime

# Set CUDA_HOME to match the base image.
ENV CUDA_HOME=/usr/local/cuda-12.6

# Install only runtime system dependencies (Java for pyserini).
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
    openjdk-21-jdk-headless && \
    rm -rf /var/lib/apt/lists/*

# Configure Java environment for pyserini/pyjnius.
ENV JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64
ENV JVM_PATH="/usr/lib/jvm/java-21-openjdk-amd64/lib/server/libjvm.so"

WORKDIR /app

# Copy virtual environment with Python packages from builder stage.
ENV VENV_PATH=/app/venv
COPY --from=builder ${VENV_PATH} ${VENV_PATH}

# Add venv and Java to the PATH in a single layer.
ENV PATH="${VENV_PATH}/bin:${JAVA_HOME}/bin:${PATH}"

# Copy application code from builder stage.
COPY --from=builder /app .

# Copy downloaded data from builder stage.
COPY --from=builder /data /data

# Create the configuration file.
COPY <<'CONFIG' /app/config.yaml
nuggets_path: "/data/RAVine-nuggets/rag24.test.final.nuggets.jsonl"
qrels_path: "/data/RAVine-qrels/qrels.jsonl"
agent_model_name: "meta-llama/Llama-3.1-8B-Instruct"
corpus_name: "msmarco-v2.1-doc"
mapper_path: "/data/RAVine-mapper/url2doc.msmarco-v2.1-doc.json"
eval_model: "gemini-2.5-flash-preview-05-20-nothinking"
log_dir: "/data/RAVine-logs/meta-llama/Llama-3.1-8B-Instruct"
enable_thinking: true
CONFIG

# Create and chmod the entrypoint script.
COPY --chmod=755 <<'BASH' /app/entrypoint.sh
#!/usr/bin/env bash
set -euo pipefail

# Run the evaluation from logs, which is self-contained and doesn't require a live LLM server.
# The script reads the config file and sets up the command-line arguments.
bash scripts/evaluation/run_log.sh /app/config.yaml
BASH

ENTRYPOINT ["/app/entrypoint.sh"]