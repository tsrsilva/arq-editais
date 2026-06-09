# Arq Editais

Uma aplicação web simples em Ruby para arqueólogos buscarem editais de financiamento no Brasil.

## O que faz

- Consulta uma fonte oficial do gov.br por palavras-chave e filtros básicos
- Permite filtrar por palavra-chave, região, área, financiador e orçamento máximo
- Entrega uma interface simples no navegador com Ruby e WEBrick
- Suporta OpenSearch opcional para acelerar buscas (index-first + fallback)

## Requisitos

- Ruby 3.2+

## Como executar

```bash
cd [diretorio do seu projeto]
ruby app.rb
```

Depois, abra http://127.0.0.1:4567

## Configuração local com .env (recomendado)

Para não precisar exportar variáveis manualmente em cada terminal:

```bash
cd [diretorio do seu projeto]
cp .env.example .env
```

Depois, edite o arquivo .env e preencha principalmente:

- ARQ_EDITAIS_GOVBR_API_KEY

O app carrega o .env automaticamente na inicialização.

Importante:

- o arquivo .env está no .gitignore
- não compartilhe a chave em commits, screenshots ou mensagens públicas

## Integração gov.br (passo 1)

Por padrão, o app usa uma API oficial do ecossistema gov.br/dados.gov.br:

- `ARQ_EDITAIS_GOVBR_API_URL` (default: `https://dados.gov.br/dados/api/publico/conjuntos-dados`)
- `ARQ_EDITAIS_GOVBR_API_KEY` (chave de API do Portal de Dados Abertos)
- `ARQ_EDITAIS_GOVBR_MAX_PAGES` (default: `5`, limite de páginas varridas automaticamente)

Exemplo de execução com chave:

```bash
cd [diretorio do seu projeto]
ARQ_EDITAIS_GOVBR_API_KEY="SUA_CHAVE" ruby app.rb
```

Se a chave não for informada (ou estiver inválida), a interface exibirá avisos de integração.

Observação sobre autenticação (conforme OpenAPI `https://dados.gov.br/v3/api-docs`):

- O esquema de segurança é `apiKey` no header `chave-api-dados-abertos`.
- A documentação orienta obter a chave em:
	- perfil de organização: opção "Tokens de organização" no dashboard (usuário administrador da organização)
	- perfil consumidor/gestor: área "Minha Conta"

## OpenSearch para indexação e aceleração (passo 2)

Para ligar OpenSearch como primeira camada de busca e manter fallback para conectores diretos:

- `ARQ_EDITAIS_ENABLE_OPENSEARCH=true`
- `ARQ_EDITAIS_OPENSEARCH_URL=https://seu-opensearch`
- `ARQ_EDITAIS_OPENSEARCH_INDEX=grants`
- Autenticação opcional:
	- `ARQ_EDITAIS_OPENSEARCH_API_KEY`
	- ou `ARQ_EDITAIS_OPENSEARCH_USER` + `ARQ_EDITAIS_OPENSEARCH_PASSWORD`

Exemplo:

```bash
cd [diretorio do seu projeto]
ARQ_EDITAIS_ENABLE_OPENSEARCH=true \
ARQ_EDITAIS_OPENSEARCH_URL="https://seu-opensearch" \
ARQ_EDITAIS_OPENSEARCH_INDEX="grants" \
ARQ_EDITAIS_GOVBR_API_KEY="SUA_CHAVE" \
ruby app.rb
```

Com essa configuração, a ordem é:

1. OpenSearch
2. gov.br
3. conectores HTTP adicionais (`ARQ_EDITAIS_SOURCE_URLS`)
