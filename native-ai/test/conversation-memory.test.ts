import test from "node:test";
import assert from "node:assert/strict";
import {
  DEFAULT_CONVERSATION_STATE,
  buildPresentationInstruction,
  updateConversationState,
  type ConversationTurn,
} from "../../src/lib/ai-conversation-memory.ts";

const agent = { name: "Maya", company_name: "Loja Exemplo" };

test("new conversation presents the configured agent once", () => {
  const state = { ...DEFAULT_CONVERSATION_STATE };
  const instruction = buildPresentationInstruction(state, agent);
  assert.match(instruction, /ja_se_apresentou=false/);
  assert.match(instruction, /Maya da Loja Exemplo/);
});

test("ten exchanges do not reset presentation and repeated questions are stored once", () => {
  let state = { ...DEFAULT_CONVERSATION_STATE };
  const turns: ConversationTurn[] = [];
  for (let i = 0; i < 10; i += 1) {
    turns.push({ role: "assistant", senderRole: "ia", content: i === 0 ? "Sou a Maya. Qual produto procura?" : "Perfeito, continuo com essa opção." });
    turns.push({ role: "user", senderRole: "cliente", content: "Quero saber mais." });
    state = updateConversationState(state, { text: "Quero saber mais." }, turns);
  }
  assert.equal(state.ja_se_apresentou, true);
  assert.equal(state.perguntas_ja_feitas_pela_ia.length, 1);
  assert.match(buildPresentationInstruction(state, agent), /NÃO te reapresentes/);
});

test("returning the next day retains the topic and presentation flag", () => {
  const state = updateConversationState(
    { ...DEFAULT_CONVERSATION_STATE, ja_se_apresentou: true, interesse_principal: "serviço de entrega" },
    { text: "Voltei para avançar." },
    [{ role: "assistant", senderRole: "ia", content: "Falámos sobre o serviço de entrega." }],
  );
  assert.equal(state.ja_se_apresentou, true);
  assert.equal(state.interesse_principal, "serviço de entrega");
  assert.match(buildPresentationInstruction(state, agent), /mesmo que tenham passado dias/);
});

test("owner message and negotiated discount become durable sales context", () => {
  const state = updateConversationState(
    { ...DEFAULT_CONVERSATION_STATE },
    { text: "O desconto combinado continua válido?" },
    [{ role: "assistant", senderRole: "humano_dono", content: "Consigo fazer 10% de desconto no produto." }],
  );
  assert.equal(state.ja_se_apresentou, true);
  assert.equal(state.informacoes_ja_fornecidas.length, 1);
  assert.match(state.informacoes_ja_fornecidas[0] ?? "", /10% de desconto/);
});

test("price objection moves the funnel to objection handling", () => {
  const state = updateConversationState({ ...DEFAULT_CONVERSATION_STATE }, { text: "Está muito caro para mim." }, []);
  assert.equal(state.etapa_do_funil, "objecao");
  assert.equal(state.objecoes_levantadas.length, 1);
});

test("purchase intent moves the funnel to closing", () => {
  const state = updateConversationState({ ...DEFAULT_CONVERSATION_STATE }, { text: "Quero comprar, como pago?" }, []);
  assert.equal(state.etapa_do_funil, "fechamento");
});

test("customer name and discovery need are retained", () => {
  const state = updateConversationState(
    { ...DEFAULT_CONVERSATION_STATE },
    { text: "Preciso de uma solução para organizar as entregas.", profileName: "Mateus" },
    [],
  );
  assert.equal(state.nome_cliente, "Mateus");
  assert.equal(state.etapa_do_funil, "descoberta");
  assert.match(state.necessidades_e_dores[0] ?? "", /organizar as entregas/);
});
