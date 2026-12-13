// Checks AWS Emulator through the AWS SDK for JavaScript v3 (Node.js).
//
// These tests need a running emulator. The easiest way to run them is through the
// smoke test, which starts one and sets every variable for you:
//
//     SDK_TESTS=node tests/smoke-test.sh aws-emulator-local
//
// To run them against an emulator you started yourself, export the variables from
// "Point the AWS CLI at the emulator" in the README, and also:
//
//     export NODE_EXTRA_CA_CERTS=~/.aws/emulator/9297/ca.pem
//     cd tests/sdk/node && npm install && npm test
//
// Two things differ from the AWS CLI and boto3, and they're the reason this test exists:
//   1. Node.js ignores AWS_CA_BUNDLE. It trusts the emulator's certificate only
//      through NODE_EXTRA_CA_CERTS, which must be set before Node starts.
//   2. The SDK has no environment variable for host prefixes, so each client is
//      created with disableHostPrefix: true.
// The endpoint, Region and credentials come from the same AWS_* variables as the CLI.

import { after, before, describe, test } from "node:test";
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

import { GetCallerIdentityCommand, STSClient } from "@aws-sdk/client-sts";
import {
  CreateBucketCommand,
  DeleteBucketCommand,
  DeleteObjectCommand,
  GetObjectCommand,
  PutObjectCommand,
  S3Client,
} from "@aws-sdk/client-s3";
import {
  CreateTableCommand,
  DeleteTableCommand,
  DynamoDBClient,
  waitUntilTableExists,
} from "@aws-sdk/client-dynamodb";
import { DynamoDBDocumentClient, GetCommand, PutCommand } from "@aws-sdk/lib-dynamodb";
import {
  CreateQueueCommand,
  DeleteQueueCommand,
  ReceiveMessageCommand,
  SendMessageCommand,
  SQSClient,
} from "@aws-sdk/client-sqs";

const EMULATOR_ACCOUNT = "000000000000";
const options = { disableHostPrefix: true };
const unique = (prefix) => `${prefix}-${randomUUID().slice(0, 8)}`;

if (!process.env.AWS_ENDPOINT_URL) {
  throw new Error("AWS_ENDPOINT_URL isn't set, so there's no emulator to test.");
}

// Safety first: never run these tests against a real AWS account.
before(async () => {
  const { Account } = await new STSClient(options).send(new GetCallerIdentityCommand({}));
  assert.equal(
    Account,
    EMULATOR_ACCOUNT,
    `Expected account ${EMULATOR_ACCOUNT}, got ${Account}. Requests may be going to real AWS.`,
  );
});

describe("S3", () => {
  const s3 = new S3Client(options);
  const bucket = unique("sdk-node-bucket");

  after(async () => {
    await s3.send(new DeleteObjectCommand({ Bucket: bucket, Key: "hello.txt" }));
    await s3.send(new DeleteBucketCommand({ Bucket: bucket }));
  });

  test("puts and gets an object", async () => {
    await s3.send(new CreateBucketCommand({ Bucket: bucket }));
    await s3.send(
      new PutObjectCommand({ Bucket: bucket, Key: "hello.txt", Body: "hello from node" }),
    );
    const response = await s3.send(new GetObjectCommand({ Bucket: bucket, Key: "hello.txt" }));
    assert.equal(await response.Body.transformToString(), "hello from node");
  });
});

describe("DynamoDB", () => {
  const dynamodb = new DynamoDBClient(options);
  // The document client converts JavaScript types for you: no { S: ... } wrappers.
  const documents = DynamoDBDocumentClient.from(dynamodb);
  const table = unique("sdk-node-table");

  after(async () => {
    await dynamodb.send(new DeleteTableCommand({ TableName: table }));
  });

  test("puts and gets an item", async () => {
    await dynamodb.send(
      new CreateTableCommand({
        TableName: table,
        AttributeDefinitions: [{ AttributeName: "pk", AttributeType: "S" }],
        KeySchema: [{ AttributeName: "pk", KeyType: "HASH" }],
        BillingMode: "PAY_PER_REQUEST",
      }),
    );
    await waitUntilTableExists({ client: dynamodb, maxWaitTime: 30 }, { TableName: table });

    await documents.send(
      new PutCommand({ TableName: table, Item: { pk: "item-1", message: "hello", count: 3 } }),
    );
    const { Item } = await documents.send(
      new GetCommand({ TableName: table, Key: { pk: "item-1" } }),
    );
    assert.deepEqual(Item, { pk: "item-1", message: "hello", count: 3 });
  });
});

describe("SQS", () => {
  const sqs = new SQSClient(options);
  let queueUrl;

  after(async () => {
    if (queueUrl) await sqs.send(new DeleteQueueCommand({ QueueUrl: queueUrl }));
  });

  test("sends and receives a message", async () => {
    ({ QueueUrl: queueUrl } = await sqs.send(
      new CreateQueueCommand({ QueueName: unique("sdk-node-queue") }),
    ));
    await sqs.send(new SendMessageCommand({ QueueUrl: queueUrl, MessageBody: "hello from node" }));
    const { Messages = [] } = await sqs.send(
      new ReceiveMessageCommand({ QueueUrl: queueUrl, WaitTimeSeconds: 5 }),
    );
    assert.equal(Messages.length, 1);
    assert.equal(Messages[0].Body, "hello from node");
  });
});
