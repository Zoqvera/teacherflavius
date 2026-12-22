# Integridade dos créditos de aulas

## Semântica

A tabela `private.lesson_credits` preserva o estado operacional histórico em `status`.
A coluna `revoked_at` representa o bloqueio vigente do crédito, com prioridade
sobre esse estado histórico. Assim, `status = 'available'` com
`revoked_at IS NOT NULL` pode ser correto e **não é, por si só, um erro**.

Uma revogação não deve ser convertida automaticamente em `status = 'forfeited'`,
pois isso destruiria a distinção entre revogação contratual e perda por prazo.

As RPCs estudantis `get_my_lesson_credits`, `get_my_lessons_overview` e
`book_my_lesson_replacement` ignoram ou bloqueiam os créditos revogados.

## Disponibilidade operacional dos créditos FLEXÍVEL

A auditoria do professor distingue o estado histórico `available` da disponibilidade
real para agendar aulas. Para alunos com a modalidade FLEXÍVEL habilitada,
os créditos cuja cobertura já terminou recebem o estado efetivo **Vencido**.
Os créditos futuros aparecem como **Ainda não vigente** e os contratuais
sem quitação como **Pagamento pendente**. Isso não altera os registros
históricos, os pagamentos, as reservas nem as políticas de reposição.

O painel administrativo apresenta dois indicadores separados:
`flexible_usable_today` (créditos utilizáveis nesta data, considerando
cobertura, situação financeira e ausência de reserva) e
`expired_flexible_available` (créditos vencidos que ainda têm estado
histórico `available`). Os indicadores são calculados para o fuso
`America/Sao_Paulo`. O agendamento continua submetido às demais regras
semanais, de vagas e horários; portanto, saldo válido não equivale a
reserva garantida.

## Elegibilidade dos créditos de turmas fixas e individuais

Para alunos não Flexíveis, o fim do ciclo de pagamento não cancela por si só
um direito de reposição. A auditoria considera a regra autoritativa
`private.is_student_replacement_credit_eligible`, o estado `available`,
a ausência de revogação e o critério financeiro do agendamento:
mensalidade paga ou isenta para créditos contratuais e autorização
independente de pagamento para créditos manuais.

Créditos com período de origem encerrado são classificados de forma não destrutiva:

- `fixed_historical_replacement_eligible`: direito de reposição
  atualmente preservado, ainda que a mensalidade original tenha encerrado
  sua cobertura; estado efetivo **Reposição preservada**.
- `fixed_historical_without_replacement`: crédito histórico sem
  elegibilidade atual para reposição; estado efetivo **Sem reposição**.
  Isso não equivale a perda definitiva do direito por prazo, e a situação
  pode mudar se o cadastro ou a modalidade forem regularizados.
- `fixed_replacement_usable`: créditos em `available` que passam nas
  regras de elegibilidade e pagamento, incluindo os oriundos de ciclos
  anteriores. Vagas, horários e outros requisitos ainda são verificados
  no momento da reserva.

Os três indicadores abrangem tanto QUINTETO quanto INDIVIDUAL. Nenhuma
linha da tabela de créditos é alterada pela auditoria, e os estados
históricos podem continuar como `available`. A classificação ocorre
na consulta, respeitando `America/Sao_Paulo` e sem alterar as regras
já existentes das reservas.

## Auditoria periódica

O monitor `private.run_operational_data_quality_check(boolean)` agora utiliza
`private.lesson_credit_audit_snapshot()` a cada execução existente do
health check operacional. A auditoria separa:

| Classificação | Interpretação | Severidade |
| --- | --- | --- |
| `revoked_unpaid` | Mensalidade sem pagamento ou isenção | Esperado |
| `revoked_excess` | Crédito acima do plano mensal atual, revogado | Esperado; verificar histórico se necessário |
| `revoked_review` | Revogação sem causa identificada ou sem evidência suficiente | Revisão (warning) |
| `revoked_attended_original_class` | Cancelamento preservado, presença confirmada e revogação expressamente justificada | Histórico justificado (informativo) |
| `revoked_teacher_authorized` | Crédito não utilizado e sem reserva, revogado por decisão administrativa expressa e documentada | Histórico justificado (informativo) |
| `revoked_confirmed_booking` | Revogado, mas com reserva confirmada | Crítico |
| `active_unpaid` | Contratual não revogado, porém mensalidade não quitada | Crítico |
| `active_excess` | Contratual ativo acima do plano atual e sem justificativa documentada | Revisão (warning) |
| `approved_historical_exception` | Crédito contratual pago de competência anterior, preservado por decisão expressa do professor | Histórico justificado (informativo) |
| `expired_flexible_available` | Crédito FLEXÍVEL vencido com estado histórico `available` | Histórico não utilizável (informativo) |
| `fixed_historical_replacement_eligible` | Direito de reposição válido de período financeiro encerrado | Preservado (informativo) |
| `fixed_historical_without_replacement` | Registro antigo ainda disponível no histórico, mas atualmente sem elegibilidade para reposição | Revisão (informativo) |

As exceções aprovadas ficam em `private.lesson_credit_plan_exceptions`, com
referência ao crédito, justificativa administrativa e data de aprovação. A
sincronização de mensalidades quitadas deve respeitar essas exceções sem
reescrever `credit_origin = 'contract'` e sem revogar direitos preservados.
Se uma mensalidade for estornada, a proteção de créditos não pagos mantém
precedência e a exceção não impede o bloqueio financeiro.

### Presença após cancelamento

Se o aluno comparecer à aula originalmente cancelada, o professor poderá
revogar o crédito de reposição, sem apagar o registro do cancelamento.

O motivo fica em `private.lesson_credit_revocation_justifications`, com
data e autoria. A RPC `public.justify_teacher_attended_cancelled_lesson(uuid)`
somente aceita créditos contratuais revogados e sem reserva de reposição, com
cancelamento preservado e presença confirmada no registro de frequência e
na ocorrência acadêmica.

A auditoria classifica esses casos como `revoked_attended_original_class`
apenas enquanto as evidências forem válidas. Caso contrário, mantém
`revoked_review`. Reservas ainda confirmadas e mensalidades não pagas
continuam prioritárias.

A sincronização financeira não restaura automaticamente um crédito revogado
com justificativa registrada, mesmo quando a mensalidade está quitada.

### Revogação por decisão administrativa expressa

Ao revogar créditos sem utilização ou reserva por decisão do professor,
registre individualmente em `private.lesson_credit_revocation_justifications`
o motivo `teacher_authorized_revocation`, com descrição concreta da
autorização e data do registro. Essa operação é restrita à administração
privilegiada do banco; o navegador não recebe permissão de gravação.

A classificação `revoked_teacher_authorized` exige revogação vigente,
justificativa registrada após ou no instante da revogação, estado
`available` ou `forfeited`, ausência de utilização e ausência de reserva.
Ela não prevalece sobre reserva confirmada, ausência de quitação ou
redução do plano. Sem esses requisitos, a revogação continua exigindo
revisão. Não alterar créditos, pagamentos ou históricos apenas para
regularizar o monitor.

**Limitação temporal:** `student_billing_settings.classes_per_month` descreve
o plano atual, e não necessariamente a quantidade contratada na competência
anterior. Portanto, `active_excess` e `revoked_review` sinalizam **revisão**,
nunca uma alteração automática. Não executar revogação em lote apenas por
diferença entre o plano atual e uma mensalidade antiga.

O resumo entra em `operational_data_quality_runs.metrics.lesson_credit_audit`
e os incidentes acionáveis entram nas issues do monitor global, no horário
já agendado para qualidade dos dados.

## Interface do professor

No painel `/reposicoes-admin/`, o professor encontra **Auditoria dos créditos
de aulas**, exibindo totais e até 100 registros detalhados. O rótulo principal
é o estado efetivo: quando `revoked_at IS NOT NULL`, exibe **Revogado** e
sua data, mesmo que o campo histórico seja `available` ou `scheduled`.

A consulta passa exclusivamente por `public.get_teacher_lesson_credit_audit()`,
que verifica `auth.uid()` e `public.is_teacher_admin()` no servidor. Não há
leitura direta de tabelas privadas no navegador nem operação de alteração.

## Cenários de regressão

1. **Estorno**: ao desfazer o pagamento, o crédito contratual deve ser
   revogado e ficar indisponível para reposição, independentemente do status.
2. **Novo pagamento**: quando a mensalidade voltar a ser quitada, a rotina
   canônica de sincronização pode reativar créditos a que o aluno tem direito.
3. **Redução de plano de 8 para 4 aulas**: créditos excedentes 5–8 revogados
   são classificados como `revoked_excess` e nunca entram nas opções de reserva.
4. **Crédito histórico**: créditos de competências anteriores acima do plano
   atual devem ser apenas sinalizados como `active_excess` até conferência.
5. **Reserva em crédito revogado**: uma reserva ainda confirmada produz alerta
   crítico; a função de agendamento recusa a utilização de crédito revogado.
6. **Comparecimento após cancelamento**: preservar o cancelamento, confirmar a presença e justificar a revogação.
7. **Ressincronização**: mensalidade paga não pode reativar crédito revogado com justificativa.
8. **Evidência ausente**: justificar sem presença ou cancelamento não elimina o alerta.
9. **Revogação administrativa**: uma decisão documentada para um crédito não utilizado e sem reserva deve aparecer como histórico justificado; uma decisão ausente, anterior à revogação ou incompatível com o crédito não elimina a revisão.
10. **Autorização**: estudantes não acessam a RPC administrativa, mesmo
   conhecendo seu nome.

Não há alteração no conteúdo público, nas configurações de indexação ou no sitemap.
