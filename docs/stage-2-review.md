# Revisão da etapa 2 — 06/11/2026

**Status: aberta.** O commit remoto auditado foi
`fcbf017f33f72253ff865cc3d1d54979973ba6d3`, branch
`codex/stage-2-canvas-engine`, PR #1. A documentação daquele commit já dizia
explicitamente que a etapa 2 não estava encerrada. Esta revisão substitui a
sequência de prioridades dos documentos anteriores. Teia, resolvedor de equações
e ampliação do reconhecimento permanecem congelados.

## Alterações preparadas

1. **Histórico e digitação.** Deltas estruturais bidirecionais; texto usa splice
   por `Character`, preservando emoji e caracteres combinados. Comparações de
   valores Swift evitam serializar blocos inalterados na construção do delta.
   Transações passam a atualizar apenas as linhas modificadas. Um cache de uma
   nota verifica revisão/metadados sob o lock SQLite antes de evitar releituras.
   A UI agrupa digitação consecutiva por posição, bloco, pausa de 1 s e duração
   máxima de 5 s. Colagem, mudança de posição e formatação separam operações.
   Uma operação não textual e um ramo novo após undo também separam grupos.
2. **Desenhos.** Substituição remove o registro da versão anterior quando nenhum
   bloco o utiliza. A coleta considera todas as notas, derivados e estados
   alcançáveis pelo histórico de undo e redo. Arquivos órfãos com mais de 24 h
   são recolhidos em checkpoints ociosos, no máximo uma vez a cada 5 min.
   Migração de bancos antigos poda metadados PencilKit sem referências tanto
   nos estados históricos quanto no estado atual. Arquivos PencilKit continuam
   sendo snapshots completos por gesto, mas a retenção não cresce indefinidamente.
3. **Texto entre páginas.** Novos blocos textuais de raiz em notas recebem um
   identificador de história. TextKit mede glifos, fontes e exclusões, cria
   páginas de continuação, redistribui rich text após edição e transfere a posição
   de edição ao fragmento correspondente. Páginas geradas que ficaram vazias são
   removidas apenas se não contiverem outros objetos. Caixas antigas e textos
   internos de formas continuam independentes; não são migrados silenciosamente.
4. **Views.** Objetos fora do overscan são retirados da hierarquia e seus dados
   descartados; pools limitados a 12 textos e 24 objetos. Foco/IME, seleção e
   arraste ficam fixos até terminar a interação. Imagens têm NSCache de 32 MiB.
   Foram acrescentadas quatro alças de redimensionamento. Os menus de recorte
   continuam numéricos.
5. **Prumo.** Componentes extraídos do leitor no commit
   `5334bbaa274fe4a28c7e3d74b4382922d06804f6` de `cateixeira1/prumo-pdf-ios`,
   com licença MIT preservada em `licenses/Prumo-MIT.txt`. PDF abre em leitor
   com todas as páginas, miniaturas, busca, seleção e marca-texto, além de
   desfazer/refazer dos destaques. Salvar cria um novo asset e uma operação
   reversível na nota; cancelar preserva o original. Não inclui as ferramentas
   de OCR, assinatura, organização, resumo e processamento em lote do Prumo.
6. **Aplicativo.** Host promovido de `Examples/GotItDemo` para `Apps/GotIt`,
   alvo `GotItApp`, com configuração Mac Catalyst. Bundle ID e diretório de dados
   anteriores preservados. Isso ainda não é distribuição assinada/TestFlight.
   O produto SPM `GotItCanvasUI` continua UIKit; macOS utiliza o alvo Catalyst,
   não um editor AppKit.

## Verificação disponível

- 51 testes do núcleo passaram em Swift 6.0.3/Linux após as alterações.
- Regressões novas: 80 edições numa nota com bloco vizinho de 800 mil caracteres
  ocupam um grupo; o bloco vizinho não recebe UPDATE; deltas somados ficam abaixo
  de 80 KB; undo/redo sobrevive ao restart; Unicode; descarte do ramo redo;
  assets permanecem somente enquanto o estado atual/histórico precisa deles.
- Migração de snapshots v1/v2/v3 para deltas, rollback de falhas e concorrência
  entre conexões continuam cobertos. O esquema passa a v5.
- CI do commit `693d1785ce2bb991d20e100dcc258ec828d1aadd` aprovado:
  https://github.com/cateixeira1/gotit-swift-ios/actions/runs/42255842252
- 51 testes do núcleo em Linux/macOS; compilação iOS e Mac Catalyst aprovadas.
- Em cada simulador (iPad e iPhone): 5 testes nativos e 1 teste de interface
  passaram, incluindo paginação, limite de views, PDF multipágina e desenho/reabertura.
- Publicação autorizada pelo usuário e realizada na branch do PR #1.
  O bloqueio anterior de aprovação foi resolvido. A etapa permanece aberta
  pelos critérios funcionais abaixo; aprovação do CI não equivale a conclusão.

## Critérios que impedem o encerramento

- Validar transferência do cursor, IME, teclado e desfazer após reflow no iPad e
  iPhone. **Backspace na fronteira implementado** (commit 4cb299b): na posição 0
  de um fragmento de continuação, apaga o último caractere (emoji/combinação
  inteiros) do fragmento anterior, pula páginas vazias e redistribui; composição
  IME nunca é interceptada. Falta validar em aparelho. **Seleção entre páginas**
  (9fdbee9): continua um `UITextView` por página; numa história com mais de uma
  página, uma seleção vira seleção da história, com destaque próprio em cada
  página e duas alças arrastáveis para outras páginas (rolagem perto das bordas).
  Digitar, apagar, colar, recortar, copiar (texto e RTF), formatar e "Selecionar
  tudo" agem sobre a história inteira, editada como um texto só e redistribuída
  num único desfazer (`StoryEditing`). Testes nativos de edição, desfazer e
  destaque/alças; arrastar as alças só no aparelho. Não afirmar equivalência com Word.
- **Reflow ao mover obstáculos conectado** (commit 7ec3fb3): inserir, remover,
  mover, redimensionar, girar ou mudar o contorno de um objeto, redimensionar a
  caixa da própria história ou mudar o padrão de contorno do canvas redistribui
  as histórias afetadas no mesmo lote (um único desfazer). Traços e digitação não
  disparam. Detecção pura com testes; layout TextKit verificado só por compilação
  e testes de UI existentes, não em aparelho.
- Medir latência e memória em aparelho físico, especialmente histórias longas.
  **Medição no aparelho disponível** (08/11, commit 51c9e7d): menu da nota →
  "Medir desempenho do aparelho", com dados temporários; o usuário copia o
  resultado. O mesmo código roda no CI (simulador, build Debug, não é aparelho):
  antes da paginação incremental, uma tecla custava ~190 ms numa história de 34
  páginas e 30–37 ms numa de 12. **Paginação incremental** (1cd14dd): começa na
  página anterior à editada e para na primeira página que termina onde terminava;
  teste nativo compara 40 edições aleatórias com a paginação completa. Depois
  (b33b14b, simulador Debug): 37 páginas com parágrafos, tecla no fim mediana
  11 ms, no início 16 ms; parágrafo único de 34 páginas, mediana ~30 ms e p95
  ~320 ms. Gravação SQLite por tecla (30 páginas, fora da thread principal) mediana
  ~4 ms; fila de recuperação 0,3 ms; formas 23 ms por traço (eram 107 ms; busca do
  maior quadrilátero passou de O(n⁴) a O(n³)). Faltam os números do aparelho.
  O layout/diff do documento inteiro ainda é percorrido a cada edição (é o que resta
  nos ~11 ms); não há índice espacial incremental. Conexões e a camada PencilKit
  não usam o pool de views de blocos.
- **Fonte do sistema preservada** (a1b9ce3): o texto salvo guardava o nome
  interno da fonte do sistema (".SFUI-…"), que o CoreText não resolve por nome e
  substitui por outra fonte; ao redesenhar, as quebras de linha e de página mudavam
  (página 1 passava de 2.024 para 2.296 caracteres no teste). Agora esse nome não é
  guardado e, em notas existentes, é lido como a fonte do sistema.
- **Histórico limitado por bytes** (commit 072324f): `historyByteLimit`, padrão
  32 MiB por nota, além dos 50 grupos; a entrada mais recente é sempre mantida.
  **Desenho por partes** (9fdbee9): um gesto que só acrescenta traços grava só esses
  traços como mais uma parte (`AssetReference.parts`, até 24); apagar, mover ou
  converter traços, ou a 25.ª parte, grava o desenho inteiro e libera base e partes
  antigas. Notas antigas abrem sem mudança.
- **Fila de recuperação ligada ao app** (0b56315): ver a seção abaixo.
- **IME, colar e desfazer** (testes nativos, 0b56315/1cd14dd): o fim de uma
  composição (tecla morta, kana) passa a ser salvo na hora (antes podia esperar a
  próxima tecla) e relatos repetidos do mesmo texto contam uma vez; digitação
  agrupada e colagem como passo próprio; desfazer/refazer de uma colagem que criou
  páginas. Simulados no simulador; teclado real e IME no aparelho ainda por validar.
- **Recorte com alças** (efef958): "Recortar com alças" usa os quatro cantos para
  aparar ou revelar a imagem sem mover nem reescalar os pixels visíveis, nunca
  além do original; o diálogo numérico continua como "Recorte exato (%)".
- **Imagem dentro de forma** (a5711b2): `imageMask` recorta imagem/adesivo em
  elipse, losango ou triângulo; o contorno de texto segue a máscara.
- **Estilos nomeados** (c2dee63): Título, Subtítulo, Título 1, Título 2, Corpo e
  Citação, com redefinição por nota e estilos próprios. Aplicar age sobre os
  parágrafos da seleção; "Atualizar estilo pela seleção" muda todas as ocorrências
  num único desfazer e preserva formatação manual. Os trechos guardam atributos
  concretos e só uma etiqueta do estilo.
- **Tabelas simples** (9ddeaca, testes nativos ebdc226): células com texto rico,
  inserir/excluir linhas e colunas, linha de cabeçalho, cor de célula e espessura
  da borda; segundo toque edita a célula e a linha cresce para caber o texto.
  O quadro do bloco sempre corresponde à grade (validado). Sem mesclagem nem
  fórmulas, por decisão; ambos podem entrar como campos opcionais.

Verificação desta continuação: 92 testes do núcleo e 7 nativos em Swift 6.0.3/Linux
(toolchain oficial de swift.org) e CI completo aprovado em
https://github.com/cateixeira1/gotit-swift-ios/actions/runs/42298240690

A próxima entrega deve fechar esses critérios, sem retomar Teia/equações antes
que o núcleo de edição tenha sido validado.


## Recuperação de gravações (08/11/2026)

Primeira tentativa (06/11): com a fila ligada ao host, o teste de interface de
desenho falhou 2 de 2 vezes no iPhone e a ligação foi removida (47ed923), sem
causa isolada. Segunda versão (0b56315):

- `PendingEditJournal` virou um log só de acréscimos (uma linha por edição ou por
  confirmação, esvaziado quando nada está pendente). Uma última linha cortada por
  queda é ignorada (sua edição ainda não tinha aparecido); qualquer outra linha
  danificada impede a leitura e o arquivo é preservado.
- O app grava cada edição na fila antes de mostrá-la e a retira depois do commit.
  Diferenças em relação à primeira tentativa: um problema na fila nunca bloqueia a
  edição (um aviso só), a fila em memória comanda a gravação, o documento salvo é
  aplicado antes de qualquer outro `await` e os recibos são apagados numa única
  transação quando a fila esvazia.
- Ao abrir, `replay(into:)` reaplica o que estava pendente usando os recibos: uma
  edição que o SQLite já tinha confirmado não é aplicada duas vezes. O que não puder
  ser aplicado vai para um arquivo à parte (`quarantine`), nunca é descartado.
- Testes: núcleo (reinício, linha cortada, recuperação única com edição já
  confirmada + duas pendentes, quarentena) e interface: com as gravações retidas
  (`--hold-saves`), uma página criada sobrevive ao app ser encerrado. O teste de
  desenho que falhava em 06/11 passou em iPad e iPhone com a fila ligada
  (execuções de 51c9e7d e b33b14b).
- Limite: cobre o app fechado ou encerrado; queda de energia no mesmo instante não
  (sem fsync por tecla). Não testado em aparelho.

O CI reexecuta uma vez um teste que falhe no simulador (`-retry-tests-on-failure`),
depois de uma falha de inicialização do XCUITest ("Failed to get background
assertion"); a primeira falha fica no pacote de resultados.

A estratégia de retomada dos recursos adiados está em [workflow.md](workflow.md).
Teia entra após catálogo/indexação; equações após estabilização da tinta e
validação do reconhecimento, com reavaliação na inteligência local se necessário.

## Quinto teste no aparelho e rodada 2 (08/11/2026)

Correções (a7b5fc7): calendário em folha no iPhone e popover sem adaptação no iPad
(o popover adaptado travava); stickers, post-it, calendário, imagens e PDFs entram no
primeiro espaço livre a partir do canto superior esquerdo (`Placement`, texto vazio
ignorado, sobrepõe só com a página cheia); objetos arrastados para outra página mudam
de página.

Funções novas:

- **Tabelas** (7c7ccf7): toque na primeira célula de uma linha (coluna 1) ou coluna
  (linha 1) seleciona a linha/coluna (faixa azul e alça na borda final para
  estreitar/alargar); toque duplo rápido oferece Duplicar/Excluir; segundo toque
  lento edita a célula. Botões "+" abaixo e à direita da tabela selecionada. Toque
  longo: Nova linha, Nova coluna, Editar célula, submenus Linha n / Coluna n
  (inserir, duplicar, ajustar, excluir) e Aparência. Texto justificado por padrão.
- **Lixeira** (57a3676): deslizar para a esquerda numa nota ou Teia mostra a
  lixeira em vermelho; deslizar até o fim ou tocar apaga. Esquema v7 com a tabela
  `trash`: o documento fica inteiro (conteúdo e histórico) até ser restaurado ou
  apagado para sempre (com confirmação) ou a Lixeira ser esvaziada. Nada é apagado
  automaticamente por tempo.
- **Remover fundo / vetorizar** (4fdf7bf): fotos usam o recorte de sujeito do Vision
  (`VNGenerateForegroundInstanceMaskRequest`, iOS 17); desenhos em papel ou quadro
  branco (ou quando o Vision não encontra sujeito) têm o papel tornado transparente
  (limiar de Otsu). A vetorização traça a linha média de cada traço
  (máscara de tinta, distância chanfrada para a espessura, afinamento Zhang–Suen,
  rastreamento, junção nos cruzamentos, Douglas–Peucker) e cria traços de caneta do
  PencilKit editáveis no lugar da imagem (um passo de desfazer). Escolhido em vez de
  `VNDetectContoursRequest` porque contornos circundam cada linha (viraria duas) e em
  vez de Rembg/Potrace/AutoTrace (Python; Potrace GPL; AutoTrace GPL/LGPL).
  O recorte do Vision não roda no simulador: só o caminho do papel é testado no CI.

## Sexto teste no aparelho (10/11/2026)

Retorno: mover objeto entre páginas mostrava `invalid("Empty command batch")`; remoção de
fundo ruim (borrão); stickers ficavam sob setas e texto; apagar deslizando pedia dois gestos.

Correções (`c54110f`, `e64c535`):
- O aviso vinha da paginação depois da mudança de página: quando o texto não precisa mudar, o
  resultado vazio era aplicado e dava erro. Agora é ignorado.
- Remoção de fundo abre uma prévia: "Objeto da foto" (Vision) ou "Papel ou quadro", com
  controle de sensibilidade; nada muda antes de "Aplicar". O modo papel compara cada pixel com o
  papel ao redor (iluminação desigual), remove pontinhos e uniformiza a cor da tinta. O recorte do
  Vision continua sem teste possível no simulador.
- Camadas: objeto novo ou levado a outra página fica acima dos demais daquela página; objeto
  arrastado fica por cima; filhos logo acima do pai; conectores logo acima do mais alto dos dois
  objetos ligados; "Trazer para a frente" / "Enviar para trás".
- Apagar deslizando: um gesto; passando da metade da linha, vibração leve e apaga ao soltar.
- Ao abrir uma nota o cursor fica no fim do texto (ou numa caixa nova no início da área de
  texto) e o teclado aparece.
- Cartões de nota na Teia em cinza mais escuro com contorno; Teia nova em paisagem.

Funções novas (`0554755`, `f892d53`):
- Área de texto do Word em A4 para notas novas: margens "Normal" do Word em português
  (2,5 cm em cima e embaixo, 3 cm nos lados; área de 15 × 24,7 cm). Fontes consultadas
  divergem (Canaltech fala em 2,5 cm em todos os lados); usei a predefinição "Normal" descrita
  pela Mettzer. Notas antigas mantêm 24 pt; dá para trocar em Opções do canvas.
- Cabeçalho e rodapé (imagem ou primeira página de PDF, texto, altura, alinhamento); o texto da
  nota é repaginado abaixo do cabeçalho e acima do rodapé, num passo de desfazer. Objetos podem
  invadir: enquanto se move ou redimensiona, aparece a linha tracejada cinza e o aviso.
- Numeração de páginas (rodapé/cabeçalho, alinhamento, 1 / Página 1 de N / – 1 –, número
  inicial, sem número na primeira página), também nas miniaturas.
- Ferramentas em grade por grupos com ícones maiores; páginas em grade na folha do iPhone.

CI (f892d53): 143 testes do núcleo, 35 nativos e 5 de interface em iPad e iPhone.

## Início da etapa 3 — desempenho e multimídia (11/11/2026)

- Remoção de fundo aprovada no aparelho; vetorização retirada a pedido do usuário. Pincel de
  retoque (Apagar/Recuperar, tamanho, zoom, desfazer) sobre a máscara do Vision/papel.
- Áudio: gravar, importar, tocar no bloco e transcrever no aparelho (iOS 26 `SpeechAnalyzer`;
  antes, `SFSpeechRecognizer` só no aparelho). Texto numa caixa abaixo do áudio.
- Vídeo: inserir da galeria, primeiro quadro no bloco, tela cheia ao tocar.
- CI e IPA em macos-26 / Xcode 26.6 (escolha do usuário: SpeechAnalyzer + visual Liquid Glass).
  Ajustes para o iOS 26: barra do teclado com ícones (o "Concluir" saía da tela no iPhone),
  conformidades `@preconcurrency`, grade de ferramentas não preguiçosa, mais tempo para testes.
- CI (f2c417b): 36 testes nativos e os testes de interface em iPad e iPhone passando.

### Pedidos de 11/11 (madrugada) e continuação da etapa 3

- Barra acima do teclado rolável (ícones de 44 pt) com "Concluir" fixo.
- Transcrição: áudio convertido para o formato pedido pelo `SpeechAnalyzer` e enviado em
  fluxo; idioma escolhido (padrão pt-BR); aviso quando o texto sai curto demais para a duração.
  Opção de bloco próprio ("Transcrição") ao lado do áudio: direita → esquerda → abaixo → acima.
- Guias de alinhamento ao arrastar (centros e bordas com outros blocos e com a página).
- Logo na tela de abertura; "Color Software" na abertura e no rodapé do menu.
- Papel: caderno, quadriculado e xadrez, na nota toda, numa página ou meia página; tamanho do
  quadrado ajustável (0,3–2 cm), sempre quadrado.
- Escrita vira texto (opcional) na fonte escolhida. SF-Hello não é uma fonte instalável (SVGs
  da Apple, com direitos reservados); Bosk, TrashHand e Desyrel não têm licença de
  distribuição e Malam não tem acentos. Incluídas Caveat (padrão), Patrick Hand, Kalam e Indie
  Flower (OFL); o usuário pode importar fontes próprias.
- Equações escritas à mão: lidas e resolvidas por padrão (resposta em azul ao lado), com chave
  para desligar.
- Folhas abertas a partir de Ferramentas (sticker, gravador, papel, cabeçalho, importação)
  passam a abrir quando a folha de Ferramentas termina de fechar (`onDismiss`), em vez de
  esperar um tempo fixo, que no iOS 26 às vezes não bastava.
- PDF para anotar: cada página do PDF vira uma página da nota com a página do PDF por baixo
  (até 100 por vez), para escrever, desenhar e digitar por cima; a primeira página em branco
  recebe a primeira página do PDF; um só desfazer.

Já existiam e cobrem critérios da etapa 3: views fora da tela não são instanciadas, histórico
com limite de grupos e bytes por nota, coleta de assets que considera o histórico (desfazer e
refazer) e só apaga arquivos com mais de um dia.

## Pedidos de 12/11/2026

- **Transcrição recolhível**: tocar no cabeçalho do bloco de transcrição o recolhe a um quadrado
  8 pt mais largo que a altura do áudio vizinho (60 pt → 68 pt), do lado voltado para o áudio e
  centrado nele quando está ao lado; o texto fica oculto (não é apagado). Tocar no quadrado abre o
  bloco no tamanho anterior, deslocado o quanto o quadrado foi movido. Um passo de desfazer; também
  no menu ("Recolher"/"Abrir"). Campo opcional `Shape.folded` (notas antigas abrem iguais).
- **Texto nas pautas do papel caderno** (nota inteira em papel caderno): cada linha do texto da
  nota ocupa uma faixa de 0,8 cm (duas ou mais para letras grandes, a partir de ~22 pt), sem espaço
  extra entre linhas; o espaço entre parágrafos vira linhas inteiras; a caixa começa numa faixa e
  um toque põe o texto na linha sob o dedo. O TextKit coloca a altura extra de uma linha fixa acima
  das letras, então a base fica sobre a pauta (descendentes tocam a linha). Papel caderno só numa
  página ou meia página não muda o texto (a altura de linha vale para a história inteira).
- **Nota simples**: "Nova nota simples" na lista. Meia folha A4 (A5), papel amarelo pautado, margem
  vermelha, texto começando na segunda linha abaixo da faixa marrom; sem caneta, ferramentas, painel
  de páginas nem menu de inserção; tocar no papel leva o cursor ao fim do texto.
- **Letra de forma**: os traços são redesenhados como linhas pretas de espessura uniforme (a
  textura do lápis ou a largura do marcador não chegam ao Vision), com as letras a ~60 px de altura
  e margem proporcional; idioma fixo (sem detecção automática); se a leitura com correção vier
  insegura (< 0,6), é comparada com uma sem correção e fica a mais confiável.
- **Apagar deslizando**: ao soltar, a linha some num fade de 0,2 s e o espaço fecha animado; ela não
  volta a aparecer enquanto a nota vai para a Lixeira (antes voltava por um instante).

### Etapa 3: derivados e importação de mídia grande

- **Derivados** (`DerivedImages`): fotos grandes (> 2048 px ou > 1,5 MB), o primeiro quadro de
  vídeos e a primeira página de PDFs são mostrados a partir de cópias menores em Caches, criadas na
  primeira vez. Antes, cada falta no cache decodificava o original (HEIC de 12 MP, PDF inteiro lido
  na memória, gerador de quadros do vídeo) na thread principal. As cópias não fazem parte da nota
  (nem do desfazer): o asset original por hash continua a única fonte, elas são refeitas quando
  faltam e o iOS pode apagá-las. A limpeza de assets órfãos apaga também as cópias. Cache de imagens
  decodificadas passou de 32 para 64 MiB.
- **Áudio e vídeo importados em pedaços**: o hash SHA-256 é calculado lendo blocos de 1 MB e o
  arquivo é copiado (fora da thread principal), em vez de carregar o vídeo inteiro na memória.
- Escolha registrada: derivados em cache e não em `Asset.derivatives` (que entraria no histórico
  de desfazer e exigiria migrar notas antigas). Compactar vídeos ao importar fica para decidir com o
  usuário (perda de qualidade do original).

CI (`327e5fe`): 151 testes do núcleo (Linux e macOS), 48 nativos e os de interface em iPad e
iPhone aprovados (https://github.com/cateixeira1/gotit-swift-ios/actions/runs/43335034763). Entre
os nativos novos: texto na pauta, letras grandes em duas faixas, nota simples, recolher/abrir a
transcrição, "LEITE" em letra de forma lido pelo Vision, derivados e importação em pedaços. Na
execução de push do mesmo commit, um teste de interface do iPad expirou ao abrir o app no simulador
(passou na outra execução). Falta validar no aparelho.

## Pedidos de 12/11/2026 (noite)

- **Reduzir vídeo, por escolha do usuário**: no menu do vídeo, "Reduzir tamanho…" mostra o tamanho
  atual e oferece Alta (até 1080p, HEVC quando o aparelho codifica) ou Média (até 720p). A cópia
  menor substitui o vídeo num passo de desfazer; se não economizar ao menos 10 %, nada muda e o
  app avisa. Em Ferramentas › "Vídeos ao inserir" o padrão é Original; dá para escolher inserir já
  reduzido. O original continua guardado enquanto o histórico de desfazer precisar dele.

## Início da etapa 4 — catálogo: pastas

- Esquema v8: tabelas `folders` (aninhadas) e `document_folders`. Como a Lixeira, arquivar uma nota
  numa pasta fica fora da nota: não muda a revisão nem entra no desfazer.
- Lista: a pasta aberta (com "Voltar para…"), suas subpastas (com contagem) e as notas e Teias dela;
  notas novas entram na pasta aberta, que é lembrada ao reabrir o app. Menu de nota e de pasta:
  "Mover para" (início ou qualquer pasta, recuadas por nível); pasta: Renomear e Apagar.
- Apagar uma pasta nunca apaga notas: o conteúdo sobe para a pasta de cima. Uma pasta não vai para
  dentro dela mesma nem de uma subpasta. Nota na Lixeira mantém a pasta e volta para ela.
- Próximos itens da etapa 4: miniaturas por revisão, referências estáveis entre notas e indexação
  incremental para a busca.

CI (`c11b527`): 152 testes do núcleo, 50 nativos e os de interface em iPad e iPhone aprovados
(https://github.com/cateixeira1/gotit-swift-ios/actions/runs/43343445083), incluindo a redução de um
vídeo 1080p para 720p e as pastas (persistência e lista). Falta validar no aparelho.

## Etapa 4 — busca (13/11/2026)

- Esquema v9: índice FTS5 (`search_text`, tokenizador `unicode61 remove_diacritics 2`): acentos e
  maiúsculas não contam. Entram título, texto da nota, caixas de texto, post-its, transcrições,
  células de tabela e legendas de imagens, PDFs, áudios e vídeos. Escrita à mão só depois de
  convertida em texto.
- **Indexação incremental**: cada edição atualiza, na mesma transação SQLite, só os blocos cujo
  texto mudou; desfazer e refazer também. Notas apagadas para sempre saem do índice; as da Lixeira
  ficam fora dos resultados. O índice é construído a partir das notas na primeira busca (bancos
  anteriores) e de novo se `SearchText.indexVersion` mudar.
- **Busca na lista** ("Buscar nas notas"): cada palavra precisa aparecer e pode ser o começo de uma
  palavra maior ("proc" acha "processo"); procura em todas as pastas; uma linha por nota, com o
  trecho e as palavras em destaque, a pasta e quantos lugares combinaram. Tocar abre a nota na
  página do trecho, com a palavra selecionada.
- Próximos itens da etapa 4: miniaturas por revisão e referências estáveis entre notas; busca
  espacial e por significado (embeddings) depois.

CI (`e77434f`): 155 testes do núcleo (Linux e macOS, com FTS5), 51 nativos e os de interface em
iPad e iPhone aprovados (https://github.com/cateixeira1/gotit-swift-ios/actions/runs/43354628495).
Falta validar no aparelho.

## Etapa 4 — miniaturas por revisão e ligações entre notas (13/11/2026)

- **Miniaturas por revisão** (`PreviewCache`): a miniatura de cada nota fica em Caches com o número
  da revisão. Ao abrir o app ou voltar à lista, só é aberta e desenhada a nota que mudou desde a
  última miniatura (antes, todas as notas eram carregadas do SQLite e desenhadas a cada início); a
  nota aberta é desenhada da memória. A revisão anterior é apagada ao gravar a nova, e as de uma nota
  apagada para sempre também.
- **Ligações entre notas**: no menu do texto, "Ligar a outra nota…" abre a lista de notas e Teias
  (busca por título); o texto selecionado vira link, ou, sem seleção, o título da nota é escrito como
  link. O link guarda o identificador da nota (`gotit://nota/<id>`), então continua valendo se ela
  mudar de nome ou de pasta. Num texto em edição links não abrem com um toque: o menu de edição sobre
  o link mostra "Abrir “título”". Voltar retorna à nota de origem.
- **Citada em…** (menu da nota): notas e Teias que apontam para ela (links no texto, células de
  tabela e cartões de Teia), mantidas na tabela `note_links` (esquema v10) na mesma transação de cada
  edição, desfazer e refazer, junto com o índice de busca (versão 2, reconstruído uma vez).

CI (`bf671a2`): 157 testes do núcleo, 53 nativos e os de interface em iPad e iPhone aprovados,
nas duas execuções (https://github.com/cateixeira1/gotit-swift-ios/actions/runs/43367825064).
Corrigido também: duas notas apagadas no mesmo milissegundo podiam trocar de ordem na Lixeira.

## Etapa 4 — busca por significado (13/11/2026)

- **Modelo**: EmbeddingGemma 2 Text 270M, do Google (Apache 2.0, sem cadastro), no formato
  LiteRT-LM (`litert-community/embeddinggemma-2-text-270m-litert-lm`, revisão fixa `9be6e8b`,
  164.626.432 bytes, SHA-256 `2d079ee2…6fb`). Vetores de 256 das 768 dimensões (Matryoshka),
  normalizados; prompts do modelo para documento (`title: … | text: …`) e consulta
  (`task: search result | query: …`).
- **Runtime**: LiteRT-LM 0.19.1 (o mesmo que vai rodar o Gemma 4 E2B na etapa 5), em CPU. O pacote
  Swift foi copiado sem mudanças para `Packages/LiteRTLM` com o xcframework da release (verificado
  por checksum), para não clonar o repositório inteiro com Git LFS e para o núcleo continuar
  compilando no Linux. Só existe para iPhone/iPad e Simulator: no Mac Catalyst a opção não aparece
  (`platformFilter: iOS`, `canImport(LiteRTLM)`). O framework acrescenta cerca de 47 MB ao app.
- **Opcional**: "Busca por significado" na lista liga a função e baixa o modelo (165 MB) uma vez;
  o arquivo é conferido (tamanho e SHA-256) antes de usar, fica fora do backup do iCloud e pode ser
  apagado com o índice. Depois disso nada usa a internet e nada das notas sai do aparelho.
- **Índice** (esquema v11): `semantic_chunks` guarda um vetor por trecho (até 900 caracteres,
  cortado em parágrafo ou frase) de cada texto, post-it, transcrição, tabela e legenda, com o hash do
  que o modelo leu (título + trecho); `semantic_documents` guarda a revisão lida. Alguns segundos
  depois de cada mudança só os trechos novos ou alterados são lidos de novo; trechos removidos saem;
  outro modelo recomeça do zero; Lixeira fica de fora; apagar a nota apaga os vetores (cascata).
  A leitura para quando o app vai para o fundo e devolve a memória do modelo.
- **Resultados**: abaixo dos resultados por palavra, a seção "Por significado" mostra até 8 notas
  que as palavras não acharam, com o trecho mais próximo; tocar abre a nota no trecho.
- **Medido no CI com o modelo real** (Simulator, CPU): 4 trechos em 2,3–5,5 s incluindo carregar
  o modelo. Quatro consultas em português ("contrato de aluguel", "receita de sobremesa", "exame no
  hospital", "voo atrasado processo") acharam cada uma a nota do assunto em primeiro, sem as mesmas
  palavras: similaridade 0,69–0,76 com a nota certa e 0,54–0,66 com as outras. Por isso a lista
  guarda trechos com similaridade ≥ 0,66 e até 0,06 abaixo do melhor. É uma amostra pequena; os
  limiares devem ser revistos com notas reais.

CI (`6972b05`): 159 testes do núcleo, 56 nativos (3 novos da busca por significado, um deles com o
modelo real) e os de interface em iPad e iPhone aprovados
(https://github.com/cateixeira1/gotit-swift-ios/actions/runs/43478210117). Falta validar no aparelho.

## Etapa 5 — assistente com Gemma 4 E2B (13/11/2026)

- **Modelo**: Gemma 4 E2B instruído, do Google (Apache 2.0, sem cadastro), no formato LiteRT-LM
  (`litert-community/gemma-4-E2B-it-litert-lm`, revisão fixa `2d74ac4`, arquivo
  `gemma-4-E2B-it.litertlm`, 2.588.147.712 bytes, SHA-256 `18193810…a63c`). Baixado só quando a
  pessoa pede, conferido (tamanho e SHA-256), fora do backup do iCloud, pode ser apagado.
- **Download de 2,6 GB**: confere o espaço livre antes; a tela fica acesa durante o download; se
  parar (rede, app fechado, "Pausar"), "Continuar download" retoma de onde estava (dados de
  retomada do URLSession; se não servirem mais, recomeça uma vez do zero). O EmbeddingGemma usa o
  mesmo código (`ModelFile`).
- **Execução**: LiteRT-LM (o mesmo runtime da busca por significado), janela de 4.096 tokens, até
  700 tokens de resposta, temperatura 0,3, sem "thinking". Tenta a GPU primeiro e cai para o
  processador se a GPU falhar ao carregar ou se o app tiver sido fechado pelo sistema usando a GPU
  (provável falta de memória); dá para desligar a GPU. Números publicados pelo Google para iPhone 17
  Pro: GPU 56,5 tokens/s e 1.450 MB; CPU 25 tokens/s e 607 MB. O modelo é liberado quando o app
  vai para o fundo.
- **O que faz** (botão ✦ acima da caneta, ou "Assistente" na lista): resumir a nota aberta,
  criar 5 perguntas de revisão com respostas, e "Perguntar às notas": a busca por significado
  escolhe até 6 trechos (até 6.000 caracteres), o modelo responde só com eles citando [1], [2]…, e a
  lista "Fontes" mostra os trechos citados; tocar abre a nota no trecho. A resposta pode ser
  copiada ou inserida na nota (abaixo do conteúdo da página aberta, com as fontes), em texto
  simples. Notas longas são cortadas em 9.000 caracteres, e o app avisa.
- **Medido no CI com o modelo real** (Simulator do runner, CPU, cache frio): pergunta "Quando vence
  o contrato do apartamento?" com dois trechos (um de receita, um do contrato). Resposta: "O contrato
  de locação do apartamento da Rua Augusta vence em 15 de março de 2027 [2]." Primeiras palavras
  depois de 32–43 s contando o carregamento do modelo; resposta completa em 35–60 s. No aparelho o
  tempo deve ser outro (GPU, cache do LiteRT-LM preenchido após o primeiro uso) e precisa ser medido.

CI (`d3e64df`): 161 testes do núcleo, 59 nativos (3 do assistente, um com o Gemma real) e os de
interface em iPad e iPhone aprovados (https://github.com/cateixeira1/gotit-swift-ios/actions/runs/43516437871).

## Ajustes do teste no aparelho (13/11/2026)

- **Erro do assistente a partir da 2ª resposta** ("No per-layer embeddings found in inputs", do
  executor do LiteRT-LM 0.19.1): no aparelho o assistente rodava na GPU. No CI, no processador,
  todos os casos funcionaram (2ª conversa no mesmo motor, motor novo com o cache preenchido, motor
  sem cache), então o defeito é do caminho da GPU. O assistente passa a usar o processador por
  padrão (a GPU vira opção em Ajustes; o LiteRT-LM também tem aberto o problema 2814, "iOS/Metal:
  Gemma 4 corrupts digit sequences in output (clean on CPU)"). Se uma conversa falhar antes de
  escrever qualquer coisa, o modelo é carregado de novo uma vez e a pergunta é repetida.
- **Assistente como chat**: botão ✦ em todas as telas (acima da caneta quando há uma); a barra
  "Perguntar às notas" sobe com o teclado; sugestões "Resumir esta nota" e "Perguntas para revisar"
  quando há uma nota aberta; "+" escolhe as notas onde procurar (só os trechos delas; sem a busca
  por significado, o começo de cada uma). A conversa fica enquanto o app está aberto.
- **Ajustes** (lista › Ajustes): ao abrir o app (lista, nova nota, nova nota simples, última nota
  aberta), fonte padrão (texto sem fonte escolhida segue a fonte padrão), busca por significado e
  assistente (download, GPU, apagar o modelo).
- **Lista em grade** de 3 colunas com a prévia da página; o cartão inteiro abre a nota; apagar,
  mover e criar Teia ficam no toque longo.
- **Alinhamento**: o ícone da barra mostra o alinhamento do parágrafo onde está o cursor.
- **Travamento da 2ª conversa (CI)**: numa repetição do CI, a 2ª conversa no mesmo motor travou nos
  dois simuladores. O wrapper Swift do LiteRT-LM 0.19.1 solta a conversa dentro do callback final, e
  destruí-la ali pode travar a conversa seguinte (corrigido no LiteRT-LM depois da 0.19.1, commit
  4b63acd, "Allow waiting for task and session completion inside terminal callbacks"). O app agora
  guarda a última conversa e só a destrói no começo do pedido seguinte, fora do callback.

CI (`3889f30`): 161 testes do núcleo e todos os nativos e de interface aprovados em iPad e iPhone;
com o Gemma real, três conversas seguidas no mesmo motor e um motor novo funcionaram nos dois
simuladores (https://github.com/cateixeira1/gotit-swift-ios/actions/runs/43552481194).

## Ajustes de 14/11/2026 e fechamento da etapa 5

- **Resumo** do tamanho certo: cerca de 1/5 da nota (20–120 palavras, 1–6 tópicos), com pedido
  explícito para condensar e não reescrever trecho por trecho; os tokens de resposta acompanham o
  limite e o que passa dele é cortado (a lista "Pendências" fica inteira). Notas com menos de 40
  palavras não são resumidas.
- **Barra de formatação e do teclado**: o que está ligado (negrito, itálico, sublinhado, tachado,
  listas, ferramenta) aparece como botão pressionado; os menus de tamanho e de fonte marcam o item
  em uso, e o tamanho aparece ao lado do ícone.
- **Fontes na pauta**: cada fonte desce o quanto o seu descendente passa do da San Francisco, para a
  linha de base cair no mesmo ponto (medido com fontTools: descendentes Caveat 300, Patrick Hand 312,
  Indie Flower 488, Kalam 531, SF ≈ 241 milésimos). O deslocamento não é salvo.
- **Caveat maior**: ao trocar de fonte, o tamanho é convertido pela altura das maiúsculas quando
  elas diferem mais de 8% da San Francisco (só a Caveat, 610 contra ≈ 705): 18 pt viram 21 pt, e
  voltam a 18 pt ao trocar de volta. A escrita convertida em Caveat usa o mesmo ajuste.
- **Propostas validadas** ("Organizar esta nota"): o Gemma propõe título, pasta e pendências num
  formato fixo de linhas; `NoteProposals.parse` só aceita um título de até 10 palavras diferente do
  atual, uma pasta que existe (e não é a atual) e até 8 tarefas que tenham palavra ou número da
  própria nota, sem repetidas. A pessoa marca o que quer e toca em Aplicar: título e pendências viram
  edições comuns (desfazem como qualquer outra) e a pasta, uma mudança de pasta.
- **Medição no aparelho**: Ajustes › Desempenho mede também o assistente (mesma pergunta duas
  vezes: com o carregamento do modelo e com ele já carregado; 1ª palavra, total, tokens/s
  aproximados, CPU ou GPU).
- **Sem internet**: só os downloads dos modelos (EmbeddingGemma, Gemma) usam a rede. A transcrição
  do iOS 26 baixa o modelo de voz do idioma na primeira vez; sem internet o app agora diz isso
  em vez de uma falha genérica.

Falta na etapa 5, e só pode ser feito no aparelho: as medições de Ajustes › Desempenho num
iPhone 16 ou mais recente, e o teste das propostas com notas reais.

## Auditoria de segurança e desempenho (15/11/2026)

Revisão do repositório inteiro a pedido do usuário. Não foram encontrados segredos no código, SQL
montado com texto do usuário (tudo usa parâmetros; a busca só aceita letras e números), rede fora
dos dois downloads de modelo (HTTPS, revisão fixa, tamanho e SHA-256 conferidos) nem transcrição
fora do aparelho (`requiresOnDeviceRecognition`). O que mudou:

### Segurança

- **Arquivos protegidos com o aparelho bloqueado** (`DataProtection`): o banco, a fila de
  recuperação, os assets e as cópias em Caches (miniaturas e derivados) passam de "até o primeiro
  desbloqueio" (padrão do iOS: legíveis do primeiro desbloqueio até reiniciar) para
  `completeUnlessOpen`: só abrem com o aparelho desbloqueado; o que já está aberto continua
  utilizável (uma gravação que termina logo depois de a tela bloquear). Pastas passam a proteção aos
  arquivos novos; arquivos movidos para dentro (áudio, vídeo) e os que já existiam recebem a
  proteção à parte (os antigos, uma vez, fora da thread principal). Sem efeito no simulador e no
  Mac: **só dá para conferir no aparelho**.
- **Links**: só endereços `http(s)`, `mailto` e links entre notas são mostrados e guardados como
  link (`NoteLinks.isAllowed`). O diálogo "Inserir link" já filtrava; texto colado com formatação
  podia trazer qualquer esquema (`file:`, `tel:`, de outro app).
- **Temporários**: gravações, cópias de áudio/vídeo, exportação de traços e a pasta da medição
  eram apagados ao fim de cada operação, mas ficavam em `tmp` se o app fosse encerrado no meio. Ao
  abrir, o que é do app e é anterior a esta execução é removido (`TemporaryFiles`); arquivos do
  iOS, como um download de modelo interrompido, não são tocados.
- **CI**: ações fixadas por commit em vez de tag, token não deixado no checkout, limite de tempo
  nos jobs.

Avaliado e mantido: `synchronous=FULL` (decisão registrada em `document-core.md`); `secure_delete`
do SQLite não foi ligado (custaria escrita a cada edição; "apagar para sempre" continua removendo
linhas e, depois, os arquivos órfãos).

### Desempenho (medido no Linux, build de release, biblioteca de 600 notas e 12 000 blocos)

- **Índice de busca por número de linha.** Cada tecla apagava a entrada do bloco com
  `DELETE … WHERE document_id = ? AND block_id = ?`; como essas colunas não são indexadas no FTS5,
  o SQLite lia o índice inteiro (a biblioteca toda) a cada tecla: ~12 ms com 20 000 blocos, contra
  0,03 ms por `rowid`. Agora cada entrada tem um número fixo derivado da nota e do bloco
  (`SearchText.rowID`, FNV-1a de 63 bits) e é substituída ou removida por ele. Sem mudança de
  esquema: `SearchText.indexVersion` passou a 3 e o índice é refeito uma vez na primeira busca
  (uma versão anterior do app, se instalada depois, também o refaz).
- **Deltas do histórico sem decodificação por tentativa.** O valor JSON de cada bloco alterado
  (e, no desfazer/refazer, da nota inteira) era lido por `JSONValue.init(from:)`, que tenta um tipo
  depois do outro e lança um erro a cada tentativa errada. `JSONText` lê o texto JSON diretamente,
  com o mesmo resultado (teste compara os dois em documentos e valores de borda); se não conseguir
  ler algo, o decodificador antigo continua sendo usado.
- **Assets retidos sem reconstruir cada estado.** A coleta de arquivos órfãos (a cada 5 min, depois
  de uma edição) reconstruía todos os estados alcançáveis pelo histórico de todas as notas. Agora só
  a lista de assets de cada nota é seguida pelo histórico, e edições que não mexem nela são puladas;
  uma nota cujo histórico não puder ser seguido assim é reconstruída como antes. Mesmo resultado
  (teste compara os dois caminhos): **77,6 s → 0,14 s** na biblioteca de teste. Durante esse tempo
  as gravações ficavam na fila.
- **Gravação de uma tecla** (grupos de 30 teclas, com `fsync`): mediana **13,3 → 3,9 ms**, p95
  20,9 → 6,3 ms, somando o índice, os deltas, instruções SQL compiladas uma vez
  (`SQLiteConnection` guarda as instruções preparadas) e a comparação de blocos removidos por
  conjunto em vez de busca linear.
- **Busca por significado**: os vetores são comparados onde o SQLite os guarda (`scan`), ficando
  só número de linha e pontuação por trecho; o texto é lido apenas dos melhores. Antes, cada busca
  copiava o texto e o vetor de todos os trechos da biblioteca.
- Pastas de Caches criadas uma vez (eram recriadas a cada imagem mostrada).

Não alterado: layout e diff do documento na thread principal a cada tecla (os ~11 ms já
registrados acima) e `refresh()` da lista depois de cada gravação; ambos pedem medição no aparelho
antes de mexer.

Verificação: 170 testes do núcleo em Swift 6.0.3/Linux (7 novos). App e interface dependem do CI
em macOS; a proteção de arquivos, do aparelho.

## Ajustes de 16/11/2026 — menu, pastas por arrastar e numeração

- **Assistente e caneta**: nas notas com a caneta, o botão do assistente fica no canto do canvas,
  empilhado logo acima da caneta (mesma coluna, 14 pt entre os dois). Antes ele era posicionado a
  partir da borda da tela, e a barra inferior do iPhone (e o painel de ferramentas do iPad) subia a
  caneta para baixo dele. Nas demais telas continua no canto inferior direito.
- **Número de página**: "Tamanho do número" em Cabeçalho e rodapé, de 8 a 48 pt, de 1 em 1
  (`PageNumbering.size`; notas numeradas antes continuam com 11 pt e abrem sem migração).
- **Menu**: no máximo 9 notas e, abaixo, 9 Teias da pasta mostrada, as mais recentes por criação ou
  edição (`AppModel.recent`). Embaixo de cada grade, um botão da largura da lista ("Todas as Notas",
  "Todas as Teias"), seta à direita, todo ele clicável, que mostra todas, mais recentes primeiro.
- **Arte das Teias**: post-its amarelos ligados por fios sobre o azul-petróleo do ícone, com o
  check do Got It! no centro (`TeiaArt`, fonte em `docs/art/teia.svg`).
- **Pasta por arrastar**: pressionar uma nota (ou Teia) a levanta; soltá-la sobre outra cria uma
  pasta com as duas, na pasta mostrada, numa única transação (`SQLiteStore.createFolder(…containing:)`:
  ou a pasta existe com as duas dentro, ou nada mudou). O campo do nome abre em seguida, com
  "Pasta N" em cinza claro; sem digitar, fica "Pasta N", em que N é o maior número já usado num nome
  genérico + 1 (`Folder.genericName`, sem preencher lacunas). Soltar sobre uma pasta da lista coloca
  a nota dentro dela. O menu deixou de ser uma `List`: lá a grade inteira era uma só linha, e o
  arrasto levantava (e escondia) todas as notas da linha e nunca entregava o soltar a uma nota
  (visto no aparelho, IPA 68). Agora é uma rolagem com grupos em cartões, no mesmo visual.
- **Rodapé do menu**: a marca da Color Software (quatro pontos 2 × 2 — ameixa, verde, grafite e
  cinza — como em colorsoftware.com.br) ao lado do nome, no lugar do logo do Got It!.

Verificação: 173 testes do núcleo em Swift 6.0.3/Linux (3 novos), mais 1 teste novo do app no CI. Arrastar e
soltar, o campo do nome e a posição dos botões dependem do teste no aparelho.

## Melhorias trazidas da versão Windows (27/11/2026)

O que o Got It! para Windows ganhou de 23 a 26/11 (0.1.1–0.1.4) e é compatível com o iPhone e o iPad.
A lógica pura foi portada para o `GotItDomain` com os mesmos resultados do código Python (os testes
`WindowsPortTests` comparam com saídas tiradas de `proofread.py`, `abnt.py` e `assistant.py`).

**Texto**
- Barra de cima em duas linhas, tudo à vista (`EditorWorkspace.formattingBar`): 1ª linha = palavras
  (estilo, fonte, tamanho, A+/A−, B I U S, cor do texto e marca-texto como botões divididos — o botão
  aplica a última cor, a seta escolhe); 2ª = parágrafo (4 alinhamentos, marcadores, numerada, tarefas,
  recuos, espaçamento entre linhas e depois do parágrafo, sobrescrito, subscrito, limpar formatação) e
  inserir/revisar (link, ligar nota, localizar, citação ABNT, assinatura, manter com o seguinte, tabela,
  revisar o texto), zoom e fechar teclado. Cada linha rola de lado em tela estreita.
- Régua com os marcadores do Word (`PageRuler`): recuo da 1ª linha, deslocado, esquerdo (caixinha, move
  os dois), direito e paradas de tabulação (toque põe; arrastar para fora ou dois toques tira), passo de
  0,25 cm (Option livre com teclado), aplicada ao soltar (um passo de desfazer) a todos os parágrafos da
  seleção. `ParagraphFormat` ganhou `tailIndent`, `tabStops` (padrão 1,25 cm), `keepWithNext`, `checked`
  e `listStart`, todos opcionais (notas antigas abrem iguais).
- Lista de tarefas (`TextListKind.task`): marcador ☐/☑ do próprio NSTextList; toque na caixinha marca
  (um passo de desfazer); Enter cria item desmarcado; `[] ` e `[x] ` criam.
- Listas automáticas (`AutoList`): `- `, `* `, `• ` (marcadores), `1. `/`1) ` (numerada a partir do
  número), `a) ` (letras), `[] ` (tarefas). Enter num item vazio encerra a lista; Backspace no começo do
  item tira só ele da lista.
- Títulos ficam com o parágrafo seguinte (`TextPagination.keepWithNextCut`): estilos Título, Subtítulo,
  Título 1/2 e parágrafos com "manter com o seguinte" nunca terminam uma página (a não ser que sejam tudo o
  que ela tem). Enter no fim de um título volta ao Corpo; o estilo não zera mais o recuo.
- Clicar e digitar (`clickAndType`): toque com Selecionar abaixo do texto da nota põe o cursor ali; as
  linhas em branco e o recuo só são escritos na 1ª tecla (tocar e sair não muda nada).
- Linha de assinatura (nome, segunda linha, local e data por extenso), centralizada e mantida junta.
- Marca-texto com o botão direito (mouse ou trackpad no iPad): arrastar destaca com a última cor.

**Citação ABNT** (`ABNT`, `CitationEditing`, `ABNTCitationSheet`): direta ou indireta; livro, capítulo,
artigo, página da internet, lei, jurisprudência; prévia ao vivo; NBR 10520:2023 e NBR 6023:2018; seção
REFERÊNCIAS no fim do texto, em ordem alfabética, sem repetir; fontes em `canvas.abntSources` (mesmo
formato do `abntRefs` do Windows). A citação, as referências e a fonte entram num passo só de desfazer
(`StoryEdit.custom`). O assistente só preenche os campos a partir de texto colado.

**Assistente**
- Revisar o texto (`Proofreading`, `ProofreadSheet`): frases numeradas em partes de ~1 200 caracteres;
  o Gemma devolve só as frases com erro, corrigidas; comparação palavra a palavra (`SequenceMatcher`,
  porte do difflib) aponta trecho → correção com rótulo (Acentuação, Crase, Concordância…), descarta
  reescritas. Os erros aparecem enquanto ele lê; "Corrigir" um por um ou "Corrigir tudo" (um passo).
- Decodificação especulativa (MTP) em toda conversa, com volta automática sem ela se o motor recusar.
- Perguntas para revisar: 3 a 8 conforme o tamanho, cobrindo a nota em ordem, com as respostas no fim.
- Perguntas às notas sem a busca por significado: procura por qualquer palavra da pergunta (sem as
  comuns) e, sem nada, usa a nota aberta. As fontes só aparecem quando a resposta as cita.

**Objetos**: 8 alças como no Canva (cantos proporcionais, Shift livre; pílulas nos lados esticam, imagem
inclusive); legenda das imagens (menu › Legenda…) visível embaixo e no PDF; "Tipo de linha" (contínua,
tracejada, pontilhada) em formas, linhas e conexões.

**Nota**: Exportar como PDF, Exportar para o Prumo PDF (o Prumo não tem esquema de URL próprio: o PDF vai
pela lista "Abrir em…" do sistema, onde o Prumo aparece por abrir PDFs; sem app nenhum, abre a App Store)
e Imprimir. Menu: as 9 notas e 9 Teias mais recentes de todas as pastas, com o nome da pasta embaixo.

**Não trazido** (só faz sentido no Windows ou o iPhone já faz de outro jeito): leitor próprio de contas à
mão (o iPhone usa o Vision), quadriculado com um símbolo por quadrado, janela estreita e painéis que se
recolhem, núcleos físicos do processador, balão do assistente arrastável.

**A conferir no aparelho**: caixinhas das tarefas (desenho do marcador ☐/☑ pelo TextKit), régua com o
dedo e com o trackpad, clicar e digitar, arrastar com o botão direito no iPad, "Abrir em…" com o Prumo
instalado, velocidade da revisão no iPhone 16+ com MTP.
