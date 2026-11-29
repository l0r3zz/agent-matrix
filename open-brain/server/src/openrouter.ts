const DEFAULT_BASE = "https://openrouter.ai/api/v1";
const DEFAULT_EMBEDDING_MODEL = "openai/text-embedding-3-small";
const DEFAULT_METADATA_MODEL = "openai/gpt-4o-mini";

function requiredKey(name: string, fallback: string | undefined): string {
  const key = (process.env[name] || fallback || "").trim();
  if (!key) {
    throw new Error(`${name} or OPENROUTER_API_KEY is required`);
  }
  return key;
}

function embeddingConfig(): { base: string; key: string; model: string } {
  return {
    base: (process.env.EMBEDDING_BASE_URL || DEFAULT_BASE).replace(/\/$/, ""),
    key: requiredKey("EMBEDDING_API_KEY", process.env.OPENROUTER_API_KEY),
    model: process.env.EMBEDDING_MODEL || DEFAULT_EMBEDDING_MODEL,
  };
}

function metadataConfig(): { base: string; key: string; model: string } {
  const embedding = embeddingConfig();
  const key = (process.env.METADATA_API_KEY || embedding.key).trim();
  if (!key) {
    throw new Error("METADATA_API_KEY or EMBEDDING_API_KEY is required");
  }
  return {
    base: (process.env.METADATA_BASE_URL || embedding.base).replace(/\/$/, ""),
    key,
    model: process.env.METADATA_MODEL || DEFAULT_METADATA_MODEL,
  };
}

export async function getEmbedding(text: string): Promise<number[]> {
  const { base, key, model } = embeddingConfig();
  const r = await fetch(`${base}/embeddings`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${key}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      model,
      input: text,
    }),
  });

  if (!r.ok) {
    const msg = await r.text().catch(() => "");
    throw new Error(`Embeddings failed: ${r.status} ${msg}`);
  }

  const d = await r.json();
  return d.data[0].embedding;
}

export async function extractMetadata(
  text: string
): Promise<Record<string, unknown>> {
  const { base, key, model } = metadataConfig();
  const r = await fetch(`${base}/chat/completions`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${key}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      model,
      response_format: { type: "json_object" },
      messages: [
        {
          role: "system",
          content: `Extract metadata from the user's captured thought. Return JSON with:
- "people": array of people mentioned (empty if none)
- "action_items": array of implied to-dos (empty if none)
- "dates_mentioned": array of dates YYYY-MM-DD (empty if none)
- "topics": array of 1-3 short topic tags (always at least one)
- "type": one of "observation", "task", "idea", "reference", "person_note"
Only extract what's explicitly there.`,
        },
        { role: "user", content: text },
      ],
    }),
  });

  const d = await r.json();
  try {
    return JSON.parse(d.choices[0].message.content);
  } catch {
    return { topics: ["uncategorized"], type: "observation" };
  }
}
