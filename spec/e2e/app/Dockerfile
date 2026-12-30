FROM python:3-alpine
WORKDIR /app
COPY server.py mode ./
RUN test "$(cat mode)" != bad-build
CMD ["python", "server.py"]
