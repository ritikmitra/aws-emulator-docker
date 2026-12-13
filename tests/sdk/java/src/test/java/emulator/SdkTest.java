// Checks AWS Emulator through the AWS SDK for Java 2.x.
//
// These tests need a running emulator. The easiest way to run them is through the
// smoke test, which starts one and sets every variable for you:
//
//     SDK_TESTS=java tests/smoke-test.sh aws-emulator-local
//
// To run them against an emulator you started yourself, export the variables from
// "Point the AWS CLI at the emulator" in the README, then:
//
//     cd tests/sdk/java && mvn test
//
// Two things differ from the AWS CLI and boto3, and they're the reason this test exists:
//   1. Java ignores AWS_CA_BUNDLE and can't read ca.pem. The emulator writes the same
//      certificate to truststore.p12 (PKCS12, no password) next to ca.pem. pom.xml
//      passes it to the test JVM only; see the comment there for why.
//   2. The SDK has no environment variable for host prefixes, so each client is
//      created with DISABLE_HOST_PREFIX_INJECTION set to true.
// The endpoint, Region and credentials come from the same AWS_* variables as the CLI.

package emulator;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.fail;
import static org.junit.jupiter.api.Assumptions.abort;

import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Test;
import software.amazon.awssdk.core.client.config.ClientOverrideConfiguration;
import software.amazon.awssdk.core.client.config.SdkAdvancedClientOption;
import software.amazon.awssdk.core.sync.RequestBody;
import software.amazon.awssdk.services.dynamodb.DynamoDbClient;
import software.amazon.awssdk.services.dynamodb.model.AttributeDefinition;
import software.amazon.awssdk.services.dynamodb.model.AttributeValue;
import software.amazon.awssdk.services.dynamodb.model.BillingMode;
import software.amazon.awssdk.services.dynamodb.model.KeySchemaElement;
import software.amazon.awssdk.services.dynamodb.model.KeyType;
import software.amazon.awssdk.services.dynamodb.model.ScalarAttributeType;
import software.amazon.awssdk.services.s3.S3Client;
import software.amazon.awssdk.services.sqs.SqsClient;
import software.amazon.awssdk.services.sqs.model.Message;
import software.amazon.awssdk.services.sts.StsClient;

class SdkTest {
    private static final String EMULATOR_ACCOUNT = "000000000000";

    private static final ClientOverrideConfiguration OVERRIDES =
            ClientOverrideConfiguration.builder()
                    .putAdvancedOption(SdkAdvancedClientOption.DISABLE_HOST_PREFIX_INJECTION, true)
                    .build();

    private static String unique(String prefix) {
        return prefix + "-" + UUID.randomUUID().toString().substring(0, 8);
    }

    // Safety first: never run these tests against a real AWS account.
    @BeforeAll
    static void onlyAgainstTheEmulator() {
        if (System.getenv("AWS_ENDPOINT_URL") == null) {
            String reason = "AWS_ENDPOINT_URL isn't set, so there's no emulator to test";
            // The smoke test sets REQUIRE_EMULATOR=1: there, a skip can only mean
            // its setup is broken, and a skipped run must not pass as a green one.
            if ("1".equals(System.getenv("REQUIRE_EMULATOR"))) {
                fail(reason + ", but REQUIRE_EMULATOR=1 says there must be one");
            }
            abort(reason);
        }
        try (StsClient sts = StsClient.builder().overrideConfiguration(OVERRIDES).build()) {
            String account = sts.getCallerIdentity().account();
            assertEquals(
                    EMULATOR_ACCOUNT,
                    account,
                    "Requests may be going to real AWS, so no test was run");
        }
    }

    @Test
    void s3PutsAndGetsAnObject() {
        try (S3Client s3 = S3Client.builder().overrideConfiguration(OVERRIDES).build()) {
            String bucket = unique("sdk-java-bucket");
            s3.createBucket(r -> r.bucket(bucket));
            try {
                s3.putObject(r -> r.bucket(bucket).key("hello.txt"),
                        RequestBody.fromString("hello from java"));
                String body = s3.getObjectAsBytes(r -> r.bucket(bucket).key("hello.txt"))
                        .asUtf8String();
                assertEquals("hello from java", body);
            } finally {
                s3.deleteObject(r -> r.bucket(bucket).key("hello.txt"));
                s3.deleteBucket(r -> r.bucket(bucket));
            }
        }
    }

    @Test
    void dynamoDbPutsAndGetsAnItem() {
        try (DynamoDbClient dynamodb =
                DynamoDbClient.builder().overrideConfiguration(OVERRIDES).build()) {
            String table = unique("sdk-java-table");
            dynamodb.createTable(r -> r.tableName(table)
                    .attributeDefinitions(AttributeDefinition.builder()
                            .attributeName("pk").attributeType(ScalarAttributeType.S).build())
                    .keySchema(KeySchemaElement.builder()
                            .attributeName("pk").keyType(KeyType.HASH).build())
                    .billingMode(BillingMode.PAY_PER_REQUEST));
            try {
                dynamodb.waiter().waitUntilTableExists(r -> r.tableName(table));

                dynamodb.putItem(r -> r.tableName(table).item(Map.of(
                        "pk", AttributeValue.fromS("item-1"),
                        "message", AttributeValue.fromS("hello"),
                        "count", AttributeValue.fromN("3"))));
                Map<String, AttributeValue> item = dynamodb.getItem(r -> r.tableName(table)
                        .key(Map.of("pk", AttributeValue.fromS("item-1")))).item();

                assertEquals("hello", item.get("message").s());
                assertEquals("3", item.get("count").n());
            } finally {
                dynamodb.deleteTable(r -> r.tableName(table));
            }
        }
    }

    @Test
    void sqsSendsAndReceivesAMessage() {
        try (SqsClient sqs = SqsClient.builder().overrideConfiguration(OVERRIDES).build()) {
            String url = sqs.createQueue(r -> r.queueName(unique("sdk-java-queue"))).queueUrl();
            try {
                sqs.sendMessage(r -> r.queueUrl(url).messageBody("hello from java"));
                List<Message> messages = sqs.receiveMessage(r -> r.queueUrl(url)
                        .waitTimeSeconds(5)).messages();

                assertEquals(1, messages.size());
                assertEquals("hello from java", messages.get(0).body());
            } finally {
                sqs.deleteQueue(r -> r.queueUrl(url));
            }
        }
    }
}
