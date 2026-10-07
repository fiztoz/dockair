FROM python:3.12-alpine
RUN apk add --no-cache postgresql-client
WORKDIR /app
COPY app.py message.txt ./
CMD ["python3", "app.py"]
