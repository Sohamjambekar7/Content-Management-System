import { describe, it, expect, beforeAll, afterEach } from 'vitest';
import request from 'supertest';
import { createApp } from '../src/index';
import { sendConfirmationEmail, sendForgotPasswordEmail } from '../src/shared/email.util';

describe('Production Readiness, Input Validation & Email Fallback', () => {
  const originalEnv = { ...process.env };

  beforeAll(() => {
    process.env.NODE_ENV = 'test';
    process.env.JWT_SECRET = 'test_jwt_secret_key_for_easecontent_at_least_32_chars';
  });

  afterEach(() => {
    process.env = { ...originalEnv, JWT_SECRET: 'test_jwt_secret_key_for_easecontent_at_least_32_chars' };
  });

  it('rejects malformed registration payloads cleanly before touching database', async () => {
    const app = createApp();
    const res = await request(app).post('/api/auth/register').send({
      name: 'Ab',
      email: 'not-an-email',
      password: 'weak',
    });

    expect(res.status).toBe(400);
    expect(res.body.success).toBe(false);
    expect(Array.isArray(res.body.issues)).toBe(true);
    expect(res.body.issues.length).toBeGreaterThan(0);
  });

  it('requires JWT authentication on Editor Projects, Exports, and Post mutations', async () => {
    const app = createApp();

    const projectsRes = await request(app).get('/api/editor/projects');
    expect(projectsRes.status).toBe(401);

    const createProjRes = await request(app)
      .post('/api/editor/projects')
      .send({ name: 'Test Project', mediaType: 'video' });
    expect(createProjRes.status).toBe(401);

    const exportsRes = await request(app).get('/api/editor/exports');
    expect(exportsRes.status).toBe(401);

    const postRes = await request(app).post('/api/posts').send({ title: 'Hello' });
    expect(postRes.status).toBe(401);
  });

  it('blocks disallowed CORS origins in production while permitting configured FRONTEND_URL', async () => {
    process.env.NODE_ENV = 'production';
    process.env.FRONTEND_URL = 'https://easecontent.example.com';

    const app = createApp({
      checkDatabase: async () => true,
      checkQueue: async () => ({ mode: 'redis-bullmq', healthy: true }),
      checkFfmpeg: async () => true,
    });

    const allowed = await request(app)
      .get('/health')
      .set('Origin', 'https://easecontent.example.com');
    expect(allowed.status).toBe(200);
    expect(allowed.headers['access-control-allow-origin']).toBe('https://easecontent.example.com');

    const blocked = await request(app)
      .get('/health')
      .set('Origin', 'https://untrusted.attacker.invalid');
    expect(blocked.status).toBe(403);
  });

  it('skips Resend email gracefully in production unless REQUIRE_EMAIL_DELIVERY=true', async () => {
    process.env.NODE_ENV = 'production';
    delete process.env.RESEND_API_KEY;
    process.env.REQUIRE_EMAIL_DELIVERY = 'false';

    const confirmRes = await sendConfirmationEmail('creator@example.com', 'tok_123');
    expect(confirmRes).toEqual({ skipped: true });

    const resetRes = await sendForgotPasswordEmail('creator@example.com', 'tok_456');
    expect(resetRes).toEqual({ skipped: true });

    process.env.REQUIRE_EMAIL_DELIVERY = 'true';
    await expect(sendConfirmationEmail('creator@example.com', 'tok_123')).rejects.toThrow(
      /RESEND_API_KEY is required/
    );
  });
});
