package dockair;

import static org.junit.jupiter.api.Assertions.assertEquals;

import com.mongodb.client.MongoClients;
import java.sql.DriverManager;
import java.time.Duration;
import java.util.List;
import java.util.Map;
import java.util.Properties;
import org.apache.kafka.clients.consumer.ConsumerConfig;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.apache.kafka.common.serialization.StringDeserializer;
import org.apache.kafka.common.serialization.StringSerializer;
import org.bson.Document;
import org.junit.jupiter.api.Test;
import org.testcontainers.containers.GenericContainer;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.kafka.ConfluentKafkaContainer;
import org.testcontainers.kafka.KafkaContainer;
import org.testcontainers.mongodb.MongoDBContainer;
import org.testcontainers.mysql.MySQLContainer;
import org.testcontainers.postgresql.PostgreSQLContainer;
import redis.clients.jedis.Jedis;

@Testcontainers
class ModulesTest {
    @Container
    static PostgreSQLContainer postgres = new PostgreSQLContainer("postgres:17-alpine");

    @Test
    void postgresJdbc() throws Exception {
        try (var conn = DriverManager.getConnection(postgres.getJdbcUrl(), postgres.getUsername(), postgres.getPassword());
                var rs = conn.createStatement().executeQuery("select 40 + 2")) {
            rs.next();
            assertEquals(42, rs.getInt(1));
        }
    }

    @Test
    void jdbcUrlContainer() throws Exception {
        try (var conn = DriverManager.getConnection("jdbc:tc:postgresql:17-alpine:///app");
                var rs = conn.createStatement().executeQuery("select current_database()")) {
            rs.next();
            assertEquals("app", rs.getString(1));
        }
    }

    @Test
    void mysqlJdbc() throws Exception {
        try (var mysql = new MySQLContainer("mysql:8.4")) {
            mysql.start();
            try (var conn = DriverManager.getConnection(mysql.getJdbcUrl(), mysql.getUsername(), mysql.getPassword());
                    var rs = conn.createStatement().executeQuery("select 40 + 2")) {
                rs.next();
                assertEquals(42, rs.getInt(1));
            }
        }
    }

    @Test
    void mongo() {
        try (var mongo = new MongoDBContainer("mongo:7")) {
            mongo.start();
            try (var client = MongoClients.create(mongo.getConnectionString())) {
                var ok = client.getDatabase("admin").runCommand(new Document("ping", 1)).get("ok");
                assertEquals(1.0, ((Number) ok).doubleValue());
            }
        }
    }

    @Test
    void redis() {
        try (var redis = new GenericContainer<>("redis:7.4-alpine").withExposedPorts(6379)) {
            redis.start();
            try (var client = new Jedis(redis.getHost(), redis.getMappedPort(6379))) {
                client.set("proof", "redis-ok");
                assertEquals("redis-ok", client.get("proof"));
            }
        }
    }

    @Test
    void apacheKafka() {
        try (var kafka = new KafkaContainer("apache/kafka:3.9.1")) {
            kafka.start();
            roundTrip(kafka.getBootstrapServers());
        }
    }

    @Test
    void confluentKafka() {
        try (var kafka = new ConfluentKafkaContainer("confluentinc/cp-kafka:7.9.2")) {
            kafka.start();
            roundTrip(kafka.getBootstrapServers());
        }
    }

    private static void roundTrip(String bootstrap) {
        var producerProps = new Properties();
        producerProps.putAll(Map.of("bootstrap.servers", bootstrap,
                "key.serializer", StringSerializer.class.getName(), "value.serializer", StringSerializer.class.getName()));
        try (var producer = new KafkaProducer<String, String>(producerProps)) {
            producer.send(new ProducerRecord<>("proof", "k", "from-host")).get();
        } catch (Exception e) {
            throw new RuntimeException(e);
        }
        var consumerProps = new Properties();
        consumerProps.putAll(Map.of("bootstrap.servers", bootstrap, ConsumerConfig.GROUP_ID_CONFIG, "proof",
                ConsumerConfig.AUTO_OFFSET_RESET_CONFIG, "earliest",
                "key.deserializer", StringDeserializer.class.getName(),
                "value.deserializer", StringDeserializer.class.getName()));
        try (var consumer = new KafkaConsumer<String, String>(consumerProps)) {
            consumer.subscribe(List.of("proof"));
            var deadline = System.nanoTime() + Duration.ofSeconds(60).toNanos();
            while (System.nanoTime() < deadline) {
                for (var record : consumer.poll(Duration.ofSeconds(1))) {
                    assertEquals("from-host", record.value());
                    return;
                }
            }
            throw new AssertionError("no message consumed");
        }
    }
}
