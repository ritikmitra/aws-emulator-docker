"""Checks AWS Emulator through the AWS SDK for Python (boto3).

These tests need a running emulator. The easiest way to run them is through the
smoke test, which starts one and sets every variable for you:

    SDK_TESTS=python tests/smoke-test.sh aws-emulator-local

To run them against an emulator you started yourself, export the variables from
"Point the AWS CLI at the emulator" in the README, then, from the project root:

    uv run --group sdk python -m unittest discover -s tests/sdk/python -v

uv installs boto3 from the "sdk" group in pyproject.toml into .venv the first time.

boto3 reads everything it needs from those variables: AWS_ENDPOINT_URL,
AWS_CA_BUNDLE (the emulator's certificate), the credentials file and the Region.
No endpoint or certificate appears in this file, which is the point: the same
code runs against real AWS, and only the environment decides where it goes.

These tests are not discovered by the unit tests in tests/ (this folder has no
__init__.py), so CI's unit-test job never needs boto3 or an emulator.
"""

import os
import unittest
import uuid

try:
    import boto3
    from botocore.config import Config
except ImportError:  # pragma: no cover - depends on the machine
    boto3 = None

EMULATOR_ACCOUNT = "000000000000"


def skip_or_fail(reason: str):
    # The smoke test sets REQUIRE_EMULATOR=1: there, a skip can only mean its
    # setup is broken, and "OK (skipped=1)" must not pass as a green run.
    if os.environ.get("REQUIRE_EMULATOR") == "1":
        raise RuntimeError(f"{reason}, but REQUIRE_EMULATOR=1 says there must be one")
    raise unittest.SkipTest(reason)


def setUpModule():
    if boto3 is None:
        skip_or_fail("boto3 isn't installed: run with uv run --group sdk")
    if not os.environ.get("AWS_ENDPOINT_URL"):
        skip_or_fail("AWS_ENDPOINT_URL isn't set, so there's no emulator to test")

    # Safety first: never run these tests against a real AWS account.
    account = boto3.client("sts").get_caller_identity()["Account"]
    if account != EMULATOR_ACCOUNT:
        raise RuntimeError(
            f"expected account {EMULATOR_ACCOUNT}, got {account}. "
            "Requests may be going to real AWS, so no test was run."
        )


def client(service: str):
    # inject_host_prefix=False matches AWS_DISABLE_HOST_PREFIX_INJECTION=true:
    # the emulator can't receive requests whose host name the SDK has changed.
    return boto3.client(service, config=Config(inject_host_prefix=False))


def unique(prefix: str) -> str:
    return f"{prefix}-{uuid.uuid4().hex[:8]}"


class TestS3(unittest.TestCase):
    def test_put_and_get_object(self):
        s3 = client("s3")
        bucket = unique("sdk-python-bucket")
        s3.create_bucket(Bucket=bucket)
        self.addCleanup(s3.delete_bucket, Bucket=bucket)

        s3.put_object(Bucket=bucket, Key="hello.txt", Body=b"hello from boto3")
        self.addCleanup(s3.delete_object, Bucket=bucket, Key="hello.txt")

        body = s3.get_object(Bucket=bucket, Key="hello.txt")["Body"].read()
        self.assertEqual(body, b"hello from boto3")


class TestDynamoDB(unittest.TestCase):
    def test_put_and_get_item(self):
        # The resource API converts Python types for you: no {"S": ...} wrappers.
        dynamodb = boto3.resource("dynamodb", config=Config(inject_host_prefix=False))
        table = dynamodb.create_table(
            TableName=unique("sdk-python-table"),
            AttributeDefinitions=[{"AttributeName": "pk", "AttributeType": "S"}],
            KeySchema=[{"AttributeName": "pk", "KeyType": "HASH"}],
            BillingMode="PAY_PER_REQUEST",
        )
        table.wait_until_exists()
        self.addCleanup(table.delete)

        table.put_item(Item={"pk": "item-1", "message": "hello", "count": 3})
        item = table.get_item(Key={"pk": "item-1"})["Item"]
        self.assertEqual(item["message"], "hello")
        self.assertEqual(item["count"], 3)


class TestSQS(unittest.TestCase):
    def test_send_and_receive(self):
        sqs = client("sqs")
        url = sqs.create_queue(QueueName=unique("sdk-python-queue"))["QueueUrl"]
        self.addCleanup(sqs.delete_queue, QueueUrl=url)

        sqs.send_message(QueueUrl=url, MessageBody="hello from boto3")
        messages = sqs.receive_message(QueueUrl=url, WaitTimeSeconds=5).get(
            "Messages", []
        )

        self.assertEqual(len(messages), 1)
        self.assertEqual(messages[0]["Body"], "hello from boto3")


class TestSecretsManager(unittest.TestCase):
    def test_create_and_read_secret(self):
        secrets = client("secretsmanager")
        name = unique("sdk-python-secret")
        secrets.create_secret(Name=name, SecretString="hello secret")
        self.addCleanup(
            secrets.delete_secret, SecretId=name, ForceDeleteWithoutRecovery=True
        )

        value = secrets.get_secret_value(SecretId=name)["SecretString"]
        self.assertEqual(value, "hello secret")


if __name__ == "__main__":
    unittest.main()
