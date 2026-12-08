import "server-only";

import { createServerClient } from "@supabase/ssr";
import { cookies } from "next/headers";
import { cache } from "react";
import type { Database } from "./database.types";
import { getSupabasePublishableKey, getSupabaseUrl } from "./env";

/**
 * Cliente para Server Components, Route Handlers e Server Actions.
 * Continua usando a chave publishable: a sessão do usuário vem do cookie e a
 * RLS decide o que ele pode ver.
 *
 * Memoizado por requisição (React cache()): sem isso, cada Server Component
 * da mesma requisição criava sua própria instância, o que impedia
 * getGroupContext/getCurrentUser de deduplicar chamadas repetidas (cache()
 * do React compara argumentos por referência).
 */
export const createClient = cache(async function createClient() {
  const cookieStore = await cookies();

  return createServerClient<Database>(getSupabaseUrl(), getSupabasePublishableKey(), {
    cookies: {
      getAll() {
        return cookieStore.getAll();
      },
      setAll(cookiesToSet) {
        try {
          for (const { name, value, options } of cookiesToSet) {
            cookieStore.set(name, value, options);
          }
        } catch {
          // Server Component não pode escrever cookie. O middleware já cuida
          // da renovação da sessão, então ignorar aqui é seguro.
        }
      },
    },
  });
});

export interface CurrentUser {
  id: string;
  email: string | null;
}

/**
 * Usuário autenticado com o JWT verificado, ou null.
 *
 * `getClaims()` valida a assinatura do token localmente quando o projeto usa
 * chaves de assinatura assimétricas (JWKS fica em cache), sem a ida ao
 * servidor de Auth que `getUser()` faz SEMPRE — era um round-trip extra em
 * toda navegação, somado ao do proxy. Com segredo simétrico (legado) ele cai
 * sozinho numa validação no servidor, então nunca fica menos seguro.
 *
 * Memoizado por requisição: layout, página e seções chamam várias vezes.
 */
export const getCurrentUser = cache(async function getCurrentUser(
  supabase: Awaited<ReturnType<typeof createClient>>,
): Promise<CurrentUser | null> {
  const { data, error } = await supabase.auth.getClaims();
  if (error || !data?.claims?.sub) return null;
  const email = data.claims.email;
  return { id: data.claims.sub, email: typeof email === "string" ? email : null };
});
