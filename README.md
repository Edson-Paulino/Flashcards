# Lista de vídeos da imersão

Uma vez por dia, lê os canais de `channels.json` pela API oficial do YouTube e
publica a lista no ramo `lista`, de onde o app a baixa. Entram só vídeos que
tocam em outros apps e têm legenda na língua.

- `captions: "image"`: a legenda vem gravada na imagem; o canal inteiro é aceito.
- `captions: "track"`: a legenda é conferida vídeo por vídeo, até 150 por dia.
- `skip`: palavras no título que excluem o vídeo.
- `only`: o título precisa ter uma destas palavras.
- `topics`: palavras que definem o assunto; sem nenhuma, vale o `topic` do canal.
- `pinned`: vídeos escolhidos à mão, com o assunto fixo.

A chave fica em Settings > Secrets and variables > Actions, com o nome
`YOUTUBE_API_KEY`. Nunca a coloque em um arquivo.
