# Minimal v2.16 runtime overlay for configurable A2A agent-card URLs.
# Replace with the upstream Agent Zero release containing the A2A PR when available.
FROM agent0ai/agent-zero:v2.16

LABEL org.opencontainers.image.title="Agent Matrix Agent Zero A2A card overlay" \
      org.opencontainers.image.description="Agent Zero v2.16 with A2A_PUBLIC_URL and additionalInterfaces support" \
      org.opencontainers.image.base.name="agent0ai/agent-zero:v2.16"

COPY fasta2a_server.py /a0/helpers/fasta2a_server.py

RUN /opt/venv-a0/bin/python -m py_compile /a0/helpers/fasta2a_server.py
