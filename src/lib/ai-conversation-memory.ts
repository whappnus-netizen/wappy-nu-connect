export type ConversationTurn = {
  role: "user" | "assistant";
  content: string;
  senderRole?: "cliente" | "ia" | "humano_dono";
};

export type ConversationAiState = {
  ja_se_apresentou: boolean;
  nome_cliente: string | null;
  interesse_principal: string | null;
  necessidades_e_dores: string[];
  objecoes_levantadas: string[];
  informacoes_ja_fornecidas: string[];
  perguntas_ja_feitas_pela_ia: string[];
  etapa_do_funil: "saudacao" | "descoberta" | "apresentacao_da_solucao" | "objecao" | "proposta" | "fechamento" | "pos_venda";
  ultima_acao_do_cliente: string | null;
};

export const DEFAULT_CONVERSATION_STATE: ConversationAiState = {
  ja_se_apresentou: false,
  nome_cliente: null,
  interesse_principal: null,
  necessidades_e_dores: [],
  objecoes_levantadas: [],
  informacoes_ja_fornecidas: [],
  perguntas_ja_feitas_pela_ia: [],
  etapa_do_funil: "saudacao",
  ultima_acao_do_cliente: null,
};

type StateInput = { text: string; profileName?: string | null };

function pushUnique(items: string[], value: string, limit = 12): string[] {
  const normalized = value.trim().replace(/\s+/g, " ").slice(0, 240);
  if (!normalized) return items.slice(-limit);
  const exists = items.some((item) => item.toLocaleLowerCase("pt-AO") === normalized.toLocaleLowerCase("pt-AO"));
  return (exists ? items : [...items, normalized]).slice(-limit);
}

export function updateConversationState(
  previous: ConversationAiState,
  input: StateInput,
  history: ConversationTurn[],
): ConversationAiState {
  const state: ConversationAiState = {
    ...DEFAULT_CONVERSATION_STATE,
    ...previous,
    necessidades_e_dores: [...(previous.necessidades_e_dores ?? [])],
    objecoes_levantadas: [...(previous.objecoes_levantadas ?? [])],
    informacoes_ja_fornecidas: [...(previous.informacoes_ja_fornecidas ?? [])],
    perguntas_ja_feitas_pela_ia: [...(previous.perguntas_ja_feitas_pela_ia ?? [])],
  };
  const clientText = input.text.trim().slice(0, 2000);
  if (input.profileName?.trim()) state.nome_cliente = input.profileName.trim().slice(0, 100);
  if (history.some((turn) => turn.senderRole === "ia" || turn.senderRole === "humano_dono")) {
    state.ja_se_apresentou = true;
  }
  if (clientText) {
    state.ultima_acao_do_cliente = clientText.slice(0, 300);
    if (/(est[aá] caro|muito caro|n[aã]o tenho dinheiro|fora do meu or[cç]amento|mais barato)/i.test(clientText)) {
      state.objecoes_levantadas = pushUnique(state.objecoes_levantadas, "Preço/orçamento: " + clientText);
      state.etapa_do_funil = "objecao";
    } else if (/(quero comprar|quero fechar|quero adquirir|vou ficar|pode reservar|como pago|dados de pagamento|tenho interesse|pode avançar|vamos avançar|gostava de comprar)/i.test(clientText)) {
      state.etapa_do_funil = "fechamento";
    } else if (/(pre[cç]o|quanto custa|valor|disponibilidade|tem em stock|forma de pagamento|onde fica|localiza[cç][aã]o)/i.test(clientText)) {
      state.etapa_do_funil = "proposta";
    } else if (/(preciso|procuro|estou [aà] procura|tenho dificuldade|o meu problema|necessito)/i.test(clientText)) {
      state.etapa_do_funil = "descoberta";
      state.necessidades_e_dores = pushUnique(state.necessidades_e_dores, clientText);
    }
    const interest = clientText.match(/(?:procuro|preciso de|tenho interesse em|gostaria de|quero comprar|quero adquirir|quero o|quero a|quero um|quero uma)\\s+([^.!?]{3,100})/i);
    if (interest?.[1]) state.interesse_principal = interest[1].trim();
  }
  for (const turn of history) {
    if (turn.senderRole === "ia" && turn.content.includes("?")) {
      const questions = turn.content.split(/(?<=[?])\s+/).filter((part) => part.includes("?"));
      for (const question of questions) state.perguntas_ja_feitas_pela_ia = pushUnique(state.perguntas_ja_feitas_pela_ia, question, 15);
    }
    if ((turn.senderRole === "ia" || turn.senderRole === "humano_dono") &&
        /(\bKz\b|pre[cç]o|prazo|entrega|desconto|pagamento|garantia|condi[cç][aã]o)/i.test(turn.content)) {
      state.informacoes_ja_fornecidas = pushUnique(state.informacoes_ja_fornecidas, turn.content, 12);
    }
    if (turn.senderRole === "humano_dono") state.ja_se_apresentou = true;
  }
  return state;
}

export function buildConversationStatePrompt(state: ConversationAiState, summary: string): string {
  return "ESTADO PERSISTENTE DA CONVERSA (JSON; respeita e actualiza mentalmente este contexto)\n"
    + JSON.stringify(state)
    + (summary ? "\nRESUMO DAS INTERAÇÕES ANTERIORES\n" + summary : "")
    + "\nAs mensagens marcadas [HUMANO_DONO] foram enviadas pela equipa e são compromissos/contexto da empresa, não respostas da IA.";
}

export function buildPresentationInstruction(
  state: ConversationAiState,
  agent: { name?: unknown; company_name?: unknown } | null,
): string {
  if (state.ja_se_apresentou) {
    return "APRESENTAÇÃO: ja_se_apresentou=true. NÃO te reapresentes, mesmo que tenham passado dias. Cumprimenta naturalmente apenas se fizer sentido e retoma o assunto e o próximo passo já registados. Se a equipa humana já falou, continua a partir do que ela disse.";
  }
  const name = typeof agent?.name === "string" && agent.name.trim() ? agent.name.trim().slice(0, 100) : "assistente virtual";
  const company = typeof agent?.company_name === "string" && agent.company_name.trim() ? agent.company_name.trim().slice(0, 180) : "a empresa";
  return "APRESENTAÇÃO CONDICIONAL: ja_se_apresentou=false. Nesta primeira resposta, apresenta-te uma única vez, de forma breve e natural, como " + name + " da " + company + ". Não repitas a apresentação em respostas futuras. Responde também ao pedido actual; não uses uma apresentação para evitar responder.";
}
