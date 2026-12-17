type ScheduledContext = { site?: { url?: string } };

export default async (_request: Request, context: ScheduledContext): Promise<Response> => {
  const runtime = globalThis as typeof globalThis & {
    Netlify?: { env?: { get: (name: string) => string | undefined } };
  };
  const secret = runtime.Netlify?.env?.get("WHAPPNUS_AI_WORKER_SECRET")
    ?? process.env["WHAPPNUS_AI_WORKER_SECRET"];
  // Prefer the stable Netlify branch URL over a custom domain so scheduled functions
  // do not depend on the public DNS/proxy path back into the same site.
  const siteUrl = runtime.Netlify?.env?.get("WHAPPNUS_INTERNAL_SITE_URL")
    ?? process.env["WHAPPNUS_INTERNAL_SITE_URL"]
    ?? context.site?.url
    ?? process.env["URL"];
  if (!secret || !siteUrl) {
    console.error("[ai-generation-worker] missing server runtime configuration");
    return new Response("worker configuration missing", { status: 503 });
  }

  let targetHost = "unknown";
  try {
    const targetUrl = new URL("/api/public/ai/generation-complete", siteUrl);
    targetHost = targetUrl.host;
    console.info("[ai-generation-worker] invoking internal worker on", targetHost);
    const response = await fetch(targetUrl, {
      method: "POST",
      headers: { authorization: "Bearer " + secret, "content-type": "application/json" },
      body: "{}",
      signal: AbortSignal.timeout(28_000),
    });
    if (!response.ok) {
      console.error("[ai-generation-worker] backend worker returned HTTP", response.status);
      return new Response("worker invocation failed", { status: 502 });
    }
    return new Response("worker tick completed", { status: 200 });
  } catch (error) {
    const message = error instanceof Error ? error.message : "unknown";
    const cause = error && typeof error === "object" && "cause" in error
      ? (error as { cause?: unknown }).cause
      : null;
    const causeRecord = cause && typeof cause === "object" ? cause as Record<string, unknown> : {};
    console.error("[ai-generation-worker] invocation failed:", {
      message,
      targetHost,
      causeCode: typeof causeRecord["code"] === "string" ? causeRecord["code"] : null,
      causeHost: typeof causeRecord["hostname"] === "string" ? causeRecord["hostname"] : null,
      causeMessage: typeof causeRecord["message"] === "string" ? causeRecord["message"].slice(0, 180) : null,
    });
    return new Response("worker invocation failed", { status: 502 });
  }
};

export const config = {
  // Netlify scheduled functions run in UTC and only on published deploys.
  schedule: "* * * * *",
};
