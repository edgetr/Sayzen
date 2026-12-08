/** The AI providers a key can be saved for (Swift: LLMProvider). */
export type Provider = "anthropic" | "openai" | "openrouter";

/** Where each provider hands out API keys: one list, for Settings › AI and onboarding. */
export const providerKeyPages: Record<Provider, string> = {
  anthropic: "https://console.anthropic.com/settings/keys",
  openai: "https://platform.openai.com/api-keys",
  openrouter: "https://openrouter.ai/settings/keys",
};
