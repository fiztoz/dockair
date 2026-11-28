FROM python:3.12-alpine
COPY index.html /www/index.html
CMD ["python", "-m", "http.server", "8080", "--bind", "0.0.0.0", "--directory", "/www"]
