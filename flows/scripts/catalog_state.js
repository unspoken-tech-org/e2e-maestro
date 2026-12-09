// Confere pela API (não pela tela) o que os flows de catálogo gravaram.
// Roda duas vezes por flow:
//   PHASE=before  guarda as marcas e os modelos de BRAND_ID (se houver) antes da jornada;
//   PHASE=after   compara com o estado atual e falha com "esperado x obtido".
// Env do after (omitido = não confere, exceto NEW_BRANDS/NEW_MODELS, que valem "nenhum"):
//   NEW_BRANDS / NEW_MODELS  nomes gravados, exatos, separados por "|"
//   DEVICE_CUSTOMER          cliente que deve ter exatamente um aparelho, conferido contra
//   DEVICE_TYPE_ID, DEVICE_BRAND_ID, DEVICE_MODEL_ID, DEVICE_BRAND, DEVICE_MODEL
// CAT_API_URL e CAT_API_KEY vêm de db/scenarios/f28_catalogo_duplicatas.sh. A chave é só
// desta conferência: autenticar com a chave do app derrubaria a sessão do navegador.
function opt(name) {
  var value = globalThis[name]
  return value === undefined || value === null || value === 'undefined' ? '' : String(value)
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

// Todos os modelos da marca, em qualquer tipo.
function models() {
  if (!opt('BRAND_ID')) return []
  var page = read(
    http.post(CAT_API_URL + '/v1/model/search', {
      headers: headers,
      body: JSON.stringify({
        typeId: Number(opt('TYPE_ID')), brandId: Number(opt('BRAND_ID')),
        includeOtherTypes: true, page: 0, size: 50,
      }),
    }),
    'POST /v1/model/search'
  )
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

if (PHASE === 'before') {
  output.catalog = { brands: brands(), models: models() }
} else {
  expectEqual('marcas criadas', opt('NEW_BRANDS'), created(output.catalog.brands, brands()))
  expectEqual('modelos criados', opt('NEW_MODELS'), created(output.catalog.models, models()))

  if (opt('DEVICE_CUSTOMER')) {
    var devices = get('/v1/customer/' + opt('DEVICE_CUSTOMER')).customerDevices
    expectEqual('aparelhos do cliente', 1, devices.length)
    var device = get('/v1/customer-devices/' + devices[0].deviceId)
    var fields = {
      DEVICE_TYPE_ID: 'typeId', DEVICE_BRAND_ID: 'brandId', DEVICE_MODEL_ID: 'modelId',
      DEVICE_BRAND: 'brandName', DEVICE_MODEL: 'modelName',
    }
    Object.keys(fields).forEach(function (name) {
      if (opt(name)) expectEqual('aparelho.' + fields[name], opt(name), device[fields[name]])
    })
  }
}
