const AASA_BODY = JSON.stringify({
  webcredentials: {
    apps: ["7B2GP77Y4A.com.davidsansome.triptych"],
  },
});

const AASA_HEADERS = {
  "content-type": "application/json",
  "cache-control": "public, max-age=3600",
} as const;

export default {
  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname !== "/.well-known/apple-app-site-association") {
      return new Response("Not Found", { status: 404 });
    }
    if (request.method === "HEAD") {
      return new Response(null, { status: 200, headers: AASA_HEADERS });
    }
    if (request.method !== "GET") {
      return new Response("Method Not Allowed", {
        status: 405,
        headers: { allow: "GET, HEAD" },
      });
    }
    return new Response(AASA_BODY, { status: 200, headers: AASA_HEADERS });
  },
} satisfies ExportedHandler;
