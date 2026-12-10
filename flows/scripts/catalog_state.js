// Confere pela API (não pela tela) o que os flows de catálogo gravaram.
// Roda duas vezes por flow:
//   PHASE=before  guarda as marcas e os modelos de BRAND_ID (se houver) antes da jornada;
//   PHASE=after   compara com o estado atual e falha com "esperado x obtido".
// Env do after:
//   CHECKS                   o que conferir, separado por "|": models, typeId, brandId, modelId,
//                            brandName, modelName. Cada item exige a sua variável (DEVICE_* ou
//                            BRAND_ID): sem valor, o script falha em vez de pular a conferência
//   DEVICE_CUSTOMER          obrigatório: cliente que deve ter exatamente um aparelho
//   NEW_BRANDS / NEW_MODELS  nomes gravados, exatos, separados por "|" (omitido = nenhum)
// "models" só enxerga modelos já ligados à marca BRAND_ID; modelo solto não aparece na busca.
// CAT_API_URL e CAT_API_KEY vêm de db/scenarios/f28_catalogo_duplicatas.sh. A chave é só
// desta conferência: autenticar com a chave do app derrubaria a sessão do navegador.
function opt(name) {
  var value = globalThis[name]
  return value === undefined || value === null || value === 'undefined' ? '' : String(value)
}

function required(name) {
  var value = opt(name)
  if (!value) throw new Error('catalog_state.js: variável ' + name + ' sem valor')
  return value
}

function read(response, what) {
  if (!response.ok) throw new Error(what + ' -> HTTP ' + response.status + ' ' + response.body)
  return json(response.body)
}

var token = read(
  http.post(CAT_API_URL + '/api/auth/token', {
    headers: { 'Content-Type': 'application/json', 'X-API-Key': CAT_API_KEY },
    body: JSON.stringify({ appVersion: 'e2e-catalog-check' }),
  }),
  'auth'
).accessToken
var headers = { 'Content-Type': 'application/json', Authorization: 'Bearer ' + token }

function get(path) {
  return read(http.get(CAT_API_URL + path, { headers: headers }), 'GET ' + path)
}

function brands() {
  return get('/v1/brand').map(function (b) { return { id: b.idBrand, name: b.brand } })
}

// Todos os modelos ligados à marca, em qualquer tipo.
function models() {
  var page = read(
    http.post(CAT_API_URL + '/v1/model/search', {
      headers: headers,
      body: JSON.stringify({
        typeId: Number(required('TYPE_ID')), brandId: Number(required('BRAND_ID')),
        includeOtherTypes: true, page: 0, size: 50,
      }),
    }),
    'POST /v1/model/search'
  )
  if (page.totalElements !== page.content.length) {
    throw new Error('modelos da marca: ' + page.content.length + ' lidos de ' + page.totalElements)
  }
  return page.content.map(function (m) { return { id: m.idModel, name: m.model } })
}

function created(before, after) {
  var ids = before.map(function (item) { return item.id })
  return after
    .filter(function (item) { return ids.indexOf(item.id) < 0 })
    .map(function (item) { return item.name })
    .sort()
    .join('|')
}

function expectEqual(what, expected, actual) {
  if (String(expected) !== String(actual)) {
    throw new Error(what + ': esperado "' + expected + '", obtido "' + actual + '"')
  }
}

var DEVICE_CHECKS = {
  typeId: 'DEVICE_TYPE_ID', brandId: 'DEVICE_BRAND_ID', modelId: 'DEVICE_MODEL_ID',
  brandName: 'DEVICE_BRAND', modelName: 'DEVICE_MODEL',
}

if (PHASE === 'before') {
  output.catalog = { brands: brands(), models: opt('BRAND_ID') ? models() : null }
} else {
  var checks = required('CHECKS').split('|')
  expectEqual('marcas criadas', opt('NEW_BRANDS'), created(output.catalog.brands, brands()))

  var devices = get('/v1/customer/' + required('DEVICE_CUSTOMER')).customerDevices
  expectEqual('aparelhos do cliente', 1, devices.length)
  var device = get('/v1/customer-devices/' + devices[0].deviceId)
  checks.forEach(function (check) {
    if (check === 'models') {
      if (!output.catalog.models) throw new Error('catalog_state.js: PHASE=before sem BRAND_ID')
      expectEqual('modelos criados', opt('NEW_MODELS'), created(output.catalog.models, models()))
    } else if (DEVICE_CHECKS[check]) {
      expectEqual('aparelho.' + check, required(DEVICE_CHECKS[check]), device[check])
    } else {
      throw new Error('catalog_state.js: CHECKS desconhecido "' + check + '"')
    }
  })
}
