import pytest
import sqlalchemy
from kafka import KafkaConsumer, KafkaProducer
from testcontainers.community.kafka import KafkaContainer
from testcontainers.community.mongodb import MongoDbContainer
from testcontainers.community.mysql import MySqlContainer
from testcontainers.community.postgres import PostgresContainer
from testcontainers.community.redis import RedisContainer


def answer(url: str) -> int:
    engine = sqlalchemy.create_engine(url)
    try:
        with engine.connect() as connection:
            return connection.execute(sqlalchemy.text("select 40 + 2")).scalar_one()
    finally:
        engine.dispose()


def test_postgres() -> None:
    with PostgresContainer("postgres:17-alpine", username="app", password="secret", dbname="app", driver="pg8000") as postgres:
        assert answer(postgres.get_connection_url()) == 42


def test_mysql() -> None:
    with MySqlContainer("mysql:8.4", dialect="pymysql", username="app", password="secret", dbname="app") as mysql:
        assert answer(mysql.get_connection_url()) == 42


def test_mongodb() -> None:
    with MongoDbContainer("mongo:7") as mongo:
        client = mongo.get_connection_client()
        try:
            assert client.admin.command("ping")["ok"] == 1
        finally:
            client.close()


def test_redis() -> None:
    with RedisContainer("redis:7.4-alpine") as redis:
        client = redis.get_client(decode_responses=True)
        try:
            client.set("proof", "redis-ok")
            assert client.get("proof") == "redis-ok"
        finally:
            client.close()


def test_kafka(monkeypatch: pytest.MonkeyPatch) -> None:
    # "localhost" can resolve to ::1 first, and published ports are IPv4 only. kafka-python 3.0.13 never
    # tries the second address on macOS: connect_ex reports EISCONN after a refused attempt.
    monkeypatch.setattr(KafkaContainer, "get_container_host_ip", lambda self: "127.0.0.1")
    with KafkaContainer("confluentinc/cp-kafka:7.9.2").with_kraft() as kafka:
        server = kafka.get_bootstrap_server()
        # From the host, through the advertised listener on the mapped port.
        producer = KafkaProducer(bootstrap_servers=server)
        try:
            producer.send("proof", b"from-host").get(timeout=30)
        finally:
            producer.close()
        consumer = KafkaConsumer("proof", bootstrap_servers=server, auto_offset_reset="earliest", consumer_timeout_ms=30000)
        try:
            assert next(consumer).value == b"from-host"
        finally:
            consumer.close()
