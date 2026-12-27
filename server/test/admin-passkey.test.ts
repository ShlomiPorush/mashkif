import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { resetSettingsCache } from "../src/settings.js";
import { createTestDatabase, type TestDatabase, truncateAll } from "./support/database.js";
import {
  Browser,
  createHarness,
  enrollTotp,
  type Harness,
  ORIGIN,
  setUpAdmin,
} from "./support/harness.js";
import { SoftwareAuthenticator } from "./support/webauthn.js";

const RP_ID = new URL(ORIGIN).hostname;
const OTHER_ORIGIN = `https://other.${RP_ID}`;

interface CeremonyOptions {
  userVerified?: boolean;
  origin?: string;
}

let database: TestDatabase;
let harness: Harness;
let admin: Browser;

beforeAll(async () => {
  database = await createTestDatabase();
});

afterAll(async () => {
  await database?.drop();
});

beforeEach(async () => {
  await truncateAll(database.sql);
  harness = createHarness(database);
  admin = await setUpAdmin(harness);
  await enrollTotp(admin);
});

async function register(
  browser: Browser,
  authenticator: SoftwareAuthenticator,
  { userVerified = true, origin = ORIGIN }: CeremonyOptions = {},
) {
  const options = await browser.get("/api/auth/passkey/generate-register-options");
  expect(options.status).toBe(200);
  return browser.post("/api/auth/passkey/verify-registration", {
    name: "Test key",
    response: authenticator.register({
      origin,
      rpId: RP_ID,
      challenge: String(options.body.challenge),
      userVerified,
    }),
  });
}

async function authenticate(
  browser: Browser,
  authenticator: SoftwareAuthenticator,
  { userVerified = true, origin = ORIGIN }: CeremonyOptions = {},
) {
  const options = await browser.get("/api/auth/passkey/generate-authenticate-options");
  expect(options.status).toBe(200);
  expect(options.body).toMatchObject({ rpId: RP_ID, userVerification: "required" });
  return browser.post("/api/auth/passkey/verify-authentication", {
    response: authenticator.authenticate({
      origin,
      rpId: RP_ID,
      challenge: String(options.body.challenge),
      userVerified,
    }),
  });
}

const passkeyCount = async () => (await database.sql`select 1 from auth_passkey`).length;

describe("passkeys", () => {
  it("are added from a session and audited", async () => {
    expect((await register(admin, new SoftwareAuthenticator())).status).toBe(200);
    expect(await passkeyCount()).toBe(1);
    expect((await admin.get("/api/auth/passkey/list-user-passkeys")).status).toBe(200);
    const rows = await database.sql`select 1 from audit_log where action = 'passkey.added'`;
    expect(rows).toHaveLength(1);
  });

  it("sign the admin in, and the admin API accepts that session", async () => {
    const authenticator = new SoftwareAuthenticator();
    expect((await register(admin, authenticator)).status).toBe(200);
    const browser = new Browser(harness);
    expect((await authenticate(browser, authenticator)).status).toBe(200);
    expect(await browser.sessionState()).toBe("full");
    expect((await browser.get("/api/admin/agents")).status).toBe(200);
    const [row] = await database.sql`select details from audit_log
      where action = 'sign_in.succeeded' order by id desc limit 1`;
    expect(row?.details).toEqual({ method: "passkey" });
  });

  it("refuse an unknown passkey and audit the failure", async () => {
    const browser = new Browser(harness);
    expect((await authenticate(browser, new SoftwareAuthenticator())).status).toBe(401);
    expect(await browser.sessionState()).toBe("none");
    const [row] = await database.sql`select details from audit_log
      where action = 'sign_in.failed' order by id desc limit 1`;
    expect(row?.details).toEqual({ step: "passkey" });
  });

  it("no longer sign in once removed", async () => {
    const authenticator = new SoftwareAuthenticator();
    expect((await register(admin, authenticator)).status).toBe(200);
    const [row] = await database.sql`select id from auth_passkey`;
    expect((await admin.post("/api/auth/passkey/delete-passkey", { id: row?.id })).status).toBe(
      200,
    );
    expect(await passkeyCount()).toBe(0);
    expect((await authenticate(new Browser(harness), authenticator)).status).toBe(401);
    const rows = await database.sql`select 1 from audit_log where action = 'passkey.removed'`;
    expect(rows).toHaveLength(1);
  });

  it("are refused at registration without user verification", async () => {
    const reply = await register(admin, new SoftwareAuthenticator(), { userVerified: false });
    expect(reply.status).toBe(400);
    expect(reply.body.code).toBe("FAILED_TO_VERIFY_REGISTRATION");
    expect(await passkeyCount()).toBe(0);
  });

  it("are refused at sign-in without user verification, and work with it", async () => {
    const authenticator = new SoftwareAuthenticator();
    expect((await register(admin, authenticator)).status).toBe(200);
    const browser = new Browser(harness);
    expect((await authenticate(browser, authenticator, { userVerified: false })).status).toBe(400);
    expect(await browser.sessionState()).toBe("none");
    const [row] = await database.sql`select details from audit_log
      where action = 'sign_in.failed' order by id desc limit 1`;
    expect(row?.details).toEqual({ step: "passkey" });
    expect((await authenticate(browser, authenticator)).status).toBe(200);
    expect(await browser.sessionState()).toBe("full");
  });

  it("work from another origin only once it is trusted", async () => {
    const authenticator = new SoftwareAuthenticator();
    expect((await register(admin, authenticator)).status).toBe(200);
    const fromOther = { origin: OTHER_ORIGIN };
    expect((await authenticate(new Browser(harness), authenticator, fromOther)).status).toBe(400);
    await database.sql`insert into setting (key, value, updated_by)
      values ('trusted_origins', ${JSON.stringify([OTHER_ORIGIN])}::text::jsonb, 'test')`;
    resetSettingsCache();
    expect((await authenticate(new Browser(harness), authenticator, fromOther)).status).toBe(200);
  });
});
