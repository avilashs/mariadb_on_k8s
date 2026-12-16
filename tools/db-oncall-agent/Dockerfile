# The database on-call triage agent (https://github.com/avilashs/db_oncall_agent), built offline from wheels that
# hack/build-oncall-agent.sh downloads on the host against the agent's hash-locked requirements.lock: the build
# needs no network, and every dependency is a file whose hash was checked. The agent itself runs from source, as
# in its own Dockerfile (nothing installs at run time; pip is removed).
# Any image with Python 3.12 and glibc works; the default is the slim official image. A host whose Docker Hub pulls
# are rate limited can build from another (BASE_IMAGE=quay.io/fedora/python-312:latest hack/build-oncall-agent.sh).
ARG BASE_IMAGE=python:3.12-slim
FROM ${BASE_IMAGE}

USER root
RUN find / -xdev -perm /6000 -type f -exec chmod a-s {} + \
 && useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin triage
WORKDIR /app
COPY wheels /wheels
COPY requirements.lock ./
RUN python -m pip install --no-cache-dir --no-index --find-links=/wheels --require-hashes -r requirements.lock \
 && rm -rf /wheels \
 && python -m pip uninstall -y pip setuptools wheel 2>/dev/null || true
COPY src ./src
COPY runbooks ./runbooks
COPY postmortems ./postmortems
COPY eval_cases ./eval_cases
ENV PYTHONPATH=/app/src TRIAGE_RUNBOOK_DIR=/app/runbooks TRIAGE_POSTMORTEM_DIR=/app/postmortems \
    TRIAGE_EVAL_DIR=/app/eval_cases PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
USER 10001
EXPOSE 8080
ENTRYPOINT ["python", "-m", "triage_agent.cli"]
CMD ["serve"]
