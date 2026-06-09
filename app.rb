require 'json'
require 'erb'
require 'cgi'
require 'date'
require 'uri'
require 'net/http'
require 'webrick'

def load_local_env_file(file_path)
  return unless File.file?(file_path)

  File.readlines(file_path, chomp: true).each do |line|
    trimmed = line.strip
    next if trimmed.empty? || trimmed.start_with?('#')

    key, value = line.split('=', 2)
    next if key.nil? || value.nil?

    env_key = key.strip
    env_value = value.strip
    if (env_value.start_with?('"') && env_value.end_with?('"')) ||
       (env_value.start_with?("'") && env_value.end_with?("'"))
      env_value = env_value[1..-2]
    end

    ENV[env_key] = env_value unless ENV.key?(env_key)
  end
end

load_local_env_file(File.join(__dir__, '.env'))

ProviderResult = Struct.new(:grants, :total_count, :filtered_count, :errors, keyword_init: true)

class BaseGrantProvider
  def search(_params)
    raise NotImplementedError, 'Provider must implement #search(params)'
  end
end

class GovBrGrantProvider < BaseGrantProvider
  DEFAULT_OPEN_TIMEOUT = 4
  DEFAULT_READ_TIMEOUT = 12
  DEFAULT_MAX_PAGES = 5

  # Fonte inicial oficial: API CKAN do portal gov.br/dados.gov.br.
  # Pode ser trocada por outro endpoint oficial via ARQ_EDITAIS_GOVBR_API_URL.
  def initialize(api_url: ENV.fetch('ARQ_EDITAIS_GOVBR_API_URL', 'https://dados.gov.br/dados/api/publico/conjuntos-dados'),
                 api_key: ENV.fetch('ARQ_EDITAIS_GOVBR_API_KEY', ''),
                 max_pages: ENV.fetch('ARQ_EDITAIS_GOVBR_MAX_PAGES', DEFAULT_MAX_PAGES.to_s),
                 open_timeout: DEFAULT_OPEN_TIMEOUT,
                 read_timeout: DEFAULT_READ_TIMEOUT)
    @api_url = api_url.to_s.strip
    @api_key = api_key.to_s.strip
    @max_pages = [max_pages.to_i, 1].max
    @open_timeout = open_timeout
    @read_timeout = read_timeout
  end

  def search(params)
    return ProviderResult.new(grants: [], total_count: 0, filtered_count: 0, errors: ['GovBR: ARQ_EDITAIS_GOVBR_API_URL não configurada']) if @api_url.empty?

    raw_datasets = fetch_all_pages(params)
    grants = normalize_datasets(raw_datasets)

    ProviderResult.new(
      grants: grants,
      total_count: grants.count,
      filtered_count: grants.count,
      errors: []
    )
  rescue StandardError => e
    ProviderResult.new(
      grants: [],
      total_count: 0,
      filtered_count: 0,
      errors: ["GovBR: #{e.class} - #{e.message}"]
    )
  end

  private

  def fetch_all_pages(params)
    seen_ids = {}
    datasets = []

    (1..@max_pages).each do |page|
      uri = build_uri(params, page)
      payload = get_json(uri)
      page_items = payload.is_a?(Array) ? payload : []
      break if page_items.empty?

      page_items.each do |item|
        next unless item.is_a?(Hash)

        dataset_id = string_value(item['id'])
        next if !dataset_id.empty? && seen_ids[dataset_id]

        seen_ids[dataset_id] = true unless dataset_id.empty?
        datasets << item
      end
    end

    datasets
  end

  def build_uri(params, page)
    uri = URI.parse(@api_url)
    query = WEBrick::HTTPUtils.parse_query(uri.query.to_s)

    query_text = params.fetch('q', '').to_s.strip
    query['nomeConjuntoDados'] = query_text unless query_text.empty?
    query['pagina'] = page.to_s
    query['isPrivado'] = 'false' if query['isPrivado'].to_s.strip.empty?
    uri.query = URI.encode_www_form(query)
    uri
  end

  def get_json(uri)
    request = Net::HTTP::Get.new(uri)
    request['Accept'] = 'application/json'
    request['chave-api-dados-abertos'] = @api_key unless @api_key.empty?

    Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                    open_timeout: @open_timeout, read_timeout: @read_timeout) do |http|
      response = http.request(request)
      unless response.is_a?(Net::HTTPSuccess)
        raise "HTTP #{response.code}"
      end

      JSON.parse(response.body)
    end
  end

  # Formato esperado:
  # [
  #   {
  #     "id": "...",
  #     "title": "...",
  #     "nomeOrganizacao": "...",
  #     "ultimaAlteracaoMetadados": "...",
  #     "ultimaAtualizacaoDados": "..."
  #   }
  # ]
  def normalize_datasets(datasets)
    grants = datasets.map { |item| normalize_dataset(item) }.compact

    # Prioriza conjuntos com atualização vigente; em empate, mais recentes primeiro.
    grants.sort do |a, b|
      updated_cmp = (a[:is_updated] ? 0 : 1) <=> (b[:is_updated] ? 0 : 1)
      next updated_cmp unless updated_cmp.zero?

      b[:deadline].to_s <=> a[:deadline].to_s
    end
  end

  def normalize_dataset(item)
    return nil unless item.is_a?(Hash)

    title = string_value(item['title'])
    summary = string_value(item['notes'])
    return nil if title.empty? && summary.empty?

    dataset_id = string_value(item['id'])
    dataset_url = dataset_id.empty? ? '' : "https://dados.gov.br/dados/conjuntos-dados/#{dataset_id}"

    {
      title: title,
      summary: summary,
      funder: string_value(item['nomeOrganizacao']),
      region: 'Brasil',
      fields: ['Editais', 'Fomento'],
      keywords: [],
      amount_brl: 0,
      deadline: string_value(item['ultimaAtualizacaoDados'] || item['ultimaAlteracaoMetadados']),
      url: dataset_url,
      is_updated: item['isAtualizado'] == true,
      source: 'gov.br'
    }
  end

  def string_value(value)
    value.to_s.strip
  end

end

class OpenSearchGrantProvider < BaseGrantProvider
  DEFAULT_OPEN_TIMEOUT = 4
  DEFAULT_READ_TIMEOUT = 8
  DEFAULT_SIZE = 50

  def initialize(base_url: ENV.fetch('ARQ_EDITAIS_OPENSEARCH_URL', ''),
                 index_name: ENV.fetch('ARQ_EDITAIS_OPENSEARCH_INDEX', 'grants'),
                 username: ENV.fetch('ARQ_EDITAIS_OPENSEARCH_USER', ''),
                 password: ENV.fetch('ARQ_EDITAIS_OPENSEARCH_PASSWORD', ''),
                 api_key: ENV.fetch('ARQ_EDITAIS_OPENSEARCH_API_KEY', ''),
                 open_timeout: DEFAULT_OPEN_TIMEOUT,
                 read_timeout: DEFAULT_READ_TIMEOUT,
                 size: DEFAULT_SIZE)
    @base_url = base_url.to_s.strip
    @index_name = index_name.to_s.strip
    @username = username.to_s
    @password = password.to_s
    @api_key = api_key.to_s
    @open_timeout = open_timeout
    @read_timeout = read_timeout
    @size = size
  end

  def search(params)
    return ProviderResult.new(grants: [], total_count: 0, filtered_count: 0, errors: []) if @base_url.empty?

    uri = URI.parse("#{@base_url.chomp('/')}/#{@index_name}/_search")
    payload = search_payload(params)
    response = post_json(uri, payload)

    hits = response.dig('hits', 'hits') || []
    total = extract_total(response)
    grants = hits.map { |hit| normalize_hit(hit) }.compact

    ProviderResult.new(
      grants: grants,
      total_count: total,
      filtered_count: grants.count,
      errors: []
    )
  rescue StandardError => e
    ProviderResult.new(
      grants: [],
      total_count: 0,
      filtered_count: 0,
      errors: ["OpenSearch: #{e.class} - #{e.message}"]
    )
  end

  private

  def search_payload(params)
    query = params.fetch('q', '').to_s.strip
    region = params.fetch('region', '').to_s.strip
    field = params.fetch('field', '').to_s.strip
    funder = params.fetch('funder', '').to_s.strip
    max_amount = params.fetch('max_amount', '').to_s.strip

    must = []
    filter = []

    unless query.empty?
      must << {
        'multi_match' => {
          'query' => query,
          'fields' => ['title^3', 'summary^2', 'keywords^2', 'fields^1.5', 'funder', 'region'],
          'type' => 'best_fields'
        }
      }
    end

    filter << { 'match_phrase' => { 'region' => region } } unless region.empty?
    filter << { 'match_phrase' => { 'funder' => funder } } unless funder.empty?
    filter << { 'match_phrase' => { 'fields' => field } } unless field.empty?
    filter << { 'range' => { 'amount_brl' => { 'lte' => max_amount.to_i } } } unless max_amount.empty?

    must << { 'match_all' => {} } if must.empty?

    {
      'size' => @size,
      'query' => {
        'bool' => {
          'must' => must,
          'filter' => filter
        }
      },
      'sort' => [
        { 'deadline' => { 'order' => 'asc', 'unmapped_type' => 'keyword' } },
        { 'amount_brl' => { 'order' => 'desc', 'unmapped_type' => 'long' } }
      ]
    }
  end

  def post_json(uri, payload)
    request = Net::HTTP::Post.new(uri)
    request['Content-Type'] = 'application/json'
    request['Accept'] = 'application/json'
    apply_auth(request)
    request.body = JSON.generate(payload)

    Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                    open_timeout: @open_timeout, read_timeout: @read_timeout) do |http|
      response = http.request(request)
      unless response.is_a?(Net::HTTPSuccess)
        raise "HTTP #{response.code}"
      end

      JSON.parse(response.body)
    end
  end

  def apply_auth(request)
    unless @api_key.empty?
      request['Authorization'] = "ApiKey #{@api_key}"
      return
    end

    return if @username.empty?

    request.basic_auth(@username, @password)
  end

  def extract_total(response)
    total = response.dig('hits', 'total')
    return total['value'].to_i if total.is_a?(Hash)
    return total.to_i if total

    0
  end

  def normalize_hit(hit)
    source = hit['_source'] || {}
    return nil unless source.is_a?(Hash)

    fields = array_value(source['fields'] || source[:fields])
    keywords = array_value(source['keywords'] || source[:keywords])

    {
      title: string_value(source['title'] || source[:title]),
      summary: string_value(source['summary'] || source[:summary] || source['description'] || source[:description]),
      funder: string_value(source['funder'] || source[:funder]),
      region: string_value(source['region'] || source[:region]),
      fields: fields,
      keywords: keywords,
      amount_brl: integer_value(source['amount_brl'] || source[:amount_brl] || source['amount'] || source[:amount]),
      deadline: string_value(source['deadline'] || source[:deadline]),
      url: string_value(source['url'] || source[:url]),
      source: string_value(source['source'] || source[:source] || 'opensearch')
    }
  end

  def string_value(value)
    value.to_s.strip
  end

  def integer_value(value)
    value.to_i
  end

  def array_value(value)
    case value
    when Array
      value.map { |entry| entry.to_s.strip }.reject(&:empty?)
    when String
      value.split(',').map(&:strip).reject(&:empty?)
    else
      []
    end
  end
end

class ProviderChain < BaseGrantProvider
  def initialize(providers:)
    @providers = providers
  end

  def search(params)
    errors = []
    last_result = ProviderResult.new(grants: [], total_count: 0, filtered_count: 0, errors: [])

    @providers.each do |provider|
      result = provider.search(params)
      errors.concat(result.errors || [])
      last_result = result

      unless result.grants.empty?
        return ProviderResult.new(
          grants: result.grants,
          total_count: result.total_count,
          filtered_count: result.filtered_count,
          errors: errors
        )
      end
    rescue StandardError => e
      errors << "#{provider.class}: #{e.class} - #{e.message}"
    end

    ProviderResult.new(
      grants: last_result.grants,
      total_count: last_result.total_count,
      filtered_count: last_result.filtered_count,
      errors: errors
    )
  end
end

class HttpGrantProvider < BaseGrantProvider
  DEFAULT_OPEN_TIMEOUT = 4
  DEFAULT_READ_TIMEOUT = 8

  # Expects ARQ_EDITAIS_SOURCE_URLS as a comma-separated list of JSON endpoints.
  # Each endpoint should return an array or hash with opportunities data.
  def initialize(source_urls: ENV.fetch('ARQ_EDITAIS_SOURCE_URLS', ''),
                 open_timeout: DEFAULT_OPEN_TIMEOUT,
                 read_timeout: DEFAULT_READ_TIMEOUT)
    @source_urls = source_urls
      .split(',')
      .map(&:strip)
      .reject(&:empty?)
    @open_timeout = open_timeout
    @read_timeout = read_timeout
  end

  def search(params)
    return ProviderResult.new(grants: [], total_count: 0, filtered_count: 0, errors: []) if @source_urls.empty?

    errors = []
    grants = @source_urls.flat_map do |source_url|
      fetch_from_source(source_url, params, errors)
    end

    ProviderResult.new(
      grants: grants,
      total_count: grants.count,
      filtered_count: grants.count,
      errors: errors
    )
  end

  private

  def fetch_from_source(source_url, params, errors)
    uri = build_uri(source_url, params)
    response_body = get_json(uri)
    normalize_payload(source_url, response_body)
  rescue StandardError => e
    errors << "#{source_url}: #{e.class} - #{e.message}"
    []
  end

  def build_uri(source_url, params)
    uri = URI.parse(source_url)
    query = WEBrick::HTTPUtils.parse_query(uri.query.to_s)
    query.merge!(provider_query_params(params))
    uri.query = URI.encode_www_form(query)
    uri
  end

  def provider_query_params(params)
    {
      'q' => params.fetch('q', ''),
      'region' => params.fetch('region', ''),
      'field' => params.fetch('field', ''),
      'funder' => params.fetch('funder', ''),
      'max_amount' => params.fetch('max_amount', '')
    }
  end

  def get_json(uri)
    request = Net::HTTP::Get.new(uri)
    request['Accept'] = 'application/json'

    Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                    open_timeout: @open_timeout, read_timeout: @read_timeout) do |http|
      response = http.request(request)
      unless response.is_a?(Net::HTTPSuccess)
        raise "HTTP #{response.code}"
      end

      JSON.parse(response.body)
    end
  end

  # Accepts either:
  # - Array of grant-like objects
  # - Hash with key "grants" or "results" containing the array
  def normalize_payload(source_url, payload)
    collection = if payload.is_a?(Array)
      payload
    elsif payload.is_a?(Hash)
      payload['grants'] || payload['results'] || []
    else
      []
    end

    collection.map { |item| normalize_grant(source_url, item) }.compact
  end

  def normalize_grant(source_url, item)
    return nil unless item.is_a?(Hash)

    fields = array_value(item['fields'] || item[:fields])
    keywords = array_value(item['keywords'] || item[:keywords])

    {
      title: string_value(item['title'] || item[:title]),
      summary: string_value(item['summary'] || item[:summary] || item['description'] || item[:description]),
      funder: string_value(item['funder'] || item[:funder]),
      region: string_value(item['region'] || item[:region]),
      fields: fields,
      keywords: keywords,
      amount_brl: integer_value(item['amount_brl'] || item[:amount_brl] || item['amount'] || item[:amount]),
      deadline: string_value(item['deadline'] || item[:deadline]),
      url: string_value(item['url'] || item[:url]),
      source: source_url
    }
  end

  def string_value(value)
    value.to_s.strip
  end

  def integer_value(value)
    value.to_i
  end

  def array_value(value)
    case value
    when Array
      value.map { |entry| entry.to_s.strip }.reject(&:empty?)
    when String
      value.split(',').map(&:strip).reject(&:empty?)
    else
      []
    end
  end
end

class GrantSearchApp
  TEMPLATE_PATH = File.join(__dir__, 'views')

  def initialize(provider: HttpGrantProvider.new)
    @provider = provider
  end

  def call(env)
    params = normalize_params(WEBrick::HTTPUtils.parse_query(env.fetch('QUERY_STRING', '')))
    query = params.fetch('q', '').to_s.strip

    provider_result = if query.empty?
      ProviderResult.new(grants: [], total_count: 0, filtered_count: 0, errors: [])
    else
      @provider.search(params)
    end

    filtered = filter_grants(provider_result.grants, params)
    body = render_index(
      params,
      filtered,
      provider_result.total_count,
      provider_result.errors
    )

    [200, { 'Content-Type' => 'text/html; charset=utf-8' }, [body]]
  rescue StandardError => e
    [500, { 'Content-Type' => 'text/plain; charset=utf-8' }, ["Internal Server Error\n\n#{e.class}: #{e.message}"]]
  end

  def normalize_params(params)
    params.transform_values do |value|
      normalize_utf8_string(value)
    end
  end

  def filter_grants(grants, params)
    query = params.fetch('q', '').to_s.strip.downcase
    region = params.fetch('region', '').to_s.strip.downcase
    field = params.fetch('field', '').to_s.strip.downcase
    funder = params.fetch('funder', '').to_s.strip.downcase
    max_amount = params.fetch('max_amount', '').to_s.strip

    filtered = grants.select do |grant|
      matches_query = query.empty? || [grant[:title], grant[:summary], grant[:funder], grant[:region], grant[:fields].join(' '), grant[:keywords].join(' ')].join(' ').downcase.include?(query)
      matches_region = region.empty? || grant[:region].downcase.include?(region)
      matches_field = field.empty? || grant[:fields].any? { |item| item.downcase.include?(field) }
      matches_funder = funder.empty? || grant[:funder].downcase.include?(funder)
      matches_budget = max_amount.empty? || grant[:amount_brl] <= max_amount.to_i

      matches_query && matches_region && matches_field && matches_funder && matches_budget
    end

    filtered.sort_by { |grant| [grant[:deadline].to_s, -grant[:amount_brl]] }
  end

  def render_index(params, grants, total_count, provider_errors)
    template = File.read(File.join(TEMPLATE_PATH, 'layout.erb'))
    page_template = File.read(File.join(TEMPLATE_PATH, 'index.erb'))
    content = ERB.new(page_template, trim_mode: '-').result_with_hash(
      params: params,
      grants: grants,
      total_count: total_count,
      filtered_count: grants.count,
      provider_errors: provider_errors,
      stylesheet: File.read(File.join(__dir__, 'public', 'style.css'))
    )

    ERB.new(template, trim_mode: '-').result_with_hash(
      content: content,
      total_count: total_count,
      filtered_count: grants.count,
      stylesheet: File.read(File.join(__dir__, 'public', 'style.css'))
    )
  end

  def normalize_utf8_string(value)
    value.to_s
      .dup
      .force_encoding('UTF-8')
      .encode('UTF-8', invalid: :replace, undef: :replace, replace: '')
  end
end

provider_chain = ProviderChain.new(
  providers: begin
    providers = [GovBrGrantProvider.new]

    if ENV.fetch('ARQ_EDITAIS_ENABLE_OPENSEARCH', 'false').casecmp('true').zero?
      providers.unshift(OpenSearchGrantProvider.new)
      providers << HttpGrantProvider.new
    end

    providers
  end
)

app = GrantSearchApp.new(provider: provider_chain)

server = WEBrick::HTTPServer.new(
  Port: ENV.fetch('PORT', '4567').to_i,
  BindAddress: ENV.fetch('HOST', '127.0.0.1'),
  AccessLog: [],
  Logger: WEBrick::Log.new($stdout, WEBrick::Log::INFO)
)

server.mount_proc('/healthz') do |_req, res|
  res.status = 200
  res['Content-Type'] = 'application/json'
  res.body = { status: 'ok' }.to_json
end

server.mount_proc('/') do |req, res|
  status, headers, body = app.call('QUERY_STRING' => req.query_string.to_s)
  res.status = status
  headers.each { |key, value| res[key] = value }
  res.body = body.join
end

trap('INT') { server.shutdown }
trap('TERM') { server.shutdown }

puts "Grant search app running on http://#{server.config[:BindAddress]}:#{server.config[:Port]}"
server.start
