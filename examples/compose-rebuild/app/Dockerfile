FROM python:3.12-alpine
WORKDIR /app
COPY server.py message.txt ./
USER 1000:1000
CMD ["python", "server.py"]
