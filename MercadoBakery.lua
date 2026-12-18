--[[
	MERCADO DA BAKERY - tabela de estoque para Build a Bakery
	Tipo: LocalScript
	Local no Studio: StarterPlayer > StarterPlayerScripts

	Mostra o que está disponível, o que está esgotado e quanto falta para voltar,
	lendo as placas e os botões de compra que o seu cliente já enxerga.
	Só lê: não compra nada, não usa RemoteEvents e não altera o jogo.

	Ele não conhece o código interno do jogo: a leitura é pelos textos que aparecem
	(ex.: "OUT OF STOCK", "Next delivery in 04:30"). Só enxerga o que o cliente já
	carregou, então passe pelo Market uma vez; depois a contagem continua sozinha.
	Se algo aparecer errado, abra a aba "Diagnóstico" e envie o texto para ajuste.
]]

---------------------------------------------------------------------------
-- SERVIÇOS
---------------------------------------------------------------------------
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

---------------------------------------------------------------------------
-- CONFIGURAÇÕES
---------------------------------------------------------------------------
local CONFIG = {
	NOME = "MercadoBakery",
	INTERVALO = 1,       -- segundos entre leituras
	DIST_PLACA = 8,      -- studs: placa solta de estoque/preço até o item
	DIST_ENTREGA = 40,   -- studs: placa "Next delivery" até a banca
	DIST_ITEM_NOVO = 20, -- studs: item fora do catálogo precisa estar perto de outro
}

local CORES = {
	lousa = Color3.fromRGB(34, 48, 43),
	linha = Color3.fromRGB(46, 64, 57),
	giz = Color3.fromRGB(243, 239, 227),
	apagado = Color3.fromRGB(159, 178, 168),
	azul = Color3.fromRGB(79, 134, 214),
	azulClaro = Color3.fromRGB(150, 188, 238),
	verde = Color3.fromRGB(143, 209, 139),
	vermelho = Color3.fromRGB(255, 138, 122),
	manteiga = Color3.fromRGB(255, 209, 102),
}

-- Catálogo base montado a partir de guias de fãs (nov-dez/2026).
-- { nome no jogo, nome em português, banca, outros nomes aceitos (minúsculos, sem espaço) }
local CATALOGO = {
	{ "Flour", "Farinha", "Buffy" },
	{ "Butter", "Manteiga", "Buffy" },
	{ "Milk", "Leite", "Bunny" },
	{ "Egg", "Ovo", "Bunny", "eggs", "ovos" },
	{ "Chocolate", "Chocolate", "Mochi’s Exotics" },
	{ "Chocolate Chip", "Gotas de chocolate", "Mochi’s Exotics", "chocolatechips" },
	{ "Apple", "Maçã", "Mochi’s Exotics", "apples" },
	{ "Blueberry", "Mirtilo", "Mochi’s Exotics", "blueberries" },
	{ "Lemon", "Limão", "Mochi’s Exotics", "lemons" },
	{ "Apricot", "Damasco", "Farmer’s Goods", "apricots" },
	{ "Pumpkin", "Abóbora", "Farmer’s Goods", "pumpkins" },
	{ "Banana", "Banana", "Farmer’s Goods", "bananas" },
	{ "Strawberry", "Morango", "Farmer’s Goods", "strawberries" },
	{ "Carrot", "Cenoura", "Farmer’s Goods", "carrots" },
	{ "Cream Cheese", "Cream cheese", "Farmer’s Goods", "creambase", "creamcheesebase" },
	{ "Cinnamon", "Canela", "Spice Merchant" },
	{ "Almond", "Amêndoa", "Spice Merchant", "almonds", "almondflour" },
	{ "Vanilla", "Baunilha", "Spice Merchant", "vanillabean", "vanillabeans" },
	{ "Coffee", "Café", "Spice Merchant", "coffeebeans" },
	{ "Pear", "Pera", "Pomar do Otis", "pears" },
	{ "Orange", "Laranja", "Pomar do Otis", "oranges" },
}

local PALAVRAS_ESGOTADO = { "out of stock", "sold out", "no stock", "outofstock", "soldout",
	"esgotad", "sem estoque", "fora de estoque" }
local PALAVRAS_ENTREGA = { "delivery", "restock", "next stock", "new stock", "refresh",
	"entrega", "reposi", "reabast" }
local PALAVRAS_COMPRA = { "buy", "purchase", "comprar" }
-- removidas antes de reconhecer o nome ("Egg - Sold Out" vira "egg")
local RUIDO = { "out of stock", "sold out", "no stock", "in stock", "fora de estoque",
	"sem estoque", "em estoque", "esgotado", "esgotada", "estoque", "stock", "remaining",
	"left", "comprar", "purchase", "buy", "—", "–", "•", "·" }

-- nomes de pastas/objetos (em minúsculas)
local PASTAS_MERCADO = { "market", "stall", "vendor", "merchant", "orchard", "mercado" }
local PASTAS_FORA = { "pantry", "storage", "shelf", "inventory", "backpack", "hotbar",
	"recipe", "quest", "plot", "display", "mixer", "oven" }
local TELAS_FORA = { "inventory", "backpack", "hotbar", "pantry", "storage", "recipe",
	"quest", "mixer", "oven" }
-- coisas vendidas que não são ingredientes (padrões Lua)
local NAO_INGREDIENTE = { "pantry", "storage", "shelf", "upgrade", "oven", "mixer",
	"machine", "helper", "chair", "table", "counter", "case", "decor", "wall", "floor",
	"pan$", "tin$", "mold", "tray", "ramekin", "robux", "tree", "statue", "lamp", "banner",
	"ornament", "wreath", "snowman", "gamepass", "boost", "skin" }

---------------------------------------------------------------------------
-- VARIÁVEIS
---------------------------------------------------------------------------
local itens, porId, apelidos = {}, {}, {}
local cache = {}      -- id -> última leitura boa
local rastreados = {} -- textos e botões de interação do jogo
local linhas = {}     -- id -> linha da tabela
local conexoes = {}
local memoChave, memoTamanho = {}, 0
local filtro = "tudo"

-- Memórias para não repetir trabalho a cada leitura (mapas grandes têm milhares de textos)
local function fraco()
	return setmetatable({}, { __mode = "k" })
end
local classeMundo, classeTela, descartados = fraco(), fraco(), fraco()
local analiseMemo, analiseTamanho = {}, 0

local function limparMemos()
	classeMundo, classeTela, descartados = fraco(), fraco(), fraco()
end

---------------------------------------------------------------------------
-- FUNÇÕES PRINCIPAIS: leitura de texto
---------------------------------------------------------------------------
local function contem(texto, lista)
	for _, palavra in ipairs(lista) do
		if string.find(texto, palavra, 1, true) then
			return true
		end
	end
	return false
end

local function limpar(texto)
	texto = string.gsub(texto or "", "<[^>]*>", "") -- tira RichText
	texto = string.gsub(texto, "×", "x")
	return (string.lower(texto))
end

-- "Egg x5 - $5" -> "egg"
local function chave(texto)
	local pronta = memoChave[texto]
	if pronta then
		return pronta
	end
	local t = limpar(texto)
	for _, palavra in ipairs(RUIDO) do
		t = string.gsub(t, palavra, " ")
	end
	t = string.gsub(t, "%$%s*[%d%.,]+[km]?", " ")
	t = string.gsub(t, "x%s*%d+", " ")
	t = string.gsub(t, "%d+%s*x%f[%A]", " ")
	t = string.gsub(t, "[%d%p%s]+", "")
	if memoTamanho > 3000 then
		memoChave, memoTamanho = {}, 0
	end
	memoChave[texto], memoTamanho = t, memoTamanho + 1
	return t
end

local function registrarItem(nome, nomePt, banca, ...)
	local id = chave(nome)
	if porId[id] then
		return id
	end
	local item = { id = id, nome = nome, pt = nomePt or nome, banca = banca, ordem = #itens + 1 }
	table.insert(itens, item)
	porId[id] = item
	apelidos[id] = id
	for _, outro in ipairs({ ... }) do
		apelidos[outro] = id
	end
	if nomePt then
		apelidos[chave(nomePt)] = id
	end
	analiseMemo, analiseTamanho = {}, 0 -- os nomes mudaram: reanalisar os textos
	limparMemos()
	return id
end

-- Retorna esgotado (true/false, ou nil se o texto não fala de estoque) e quantidade
-- dica: o nome do rótulo sugere estoque ("StockLabel", "Qty"...)
local function lerEstoque(t, dica, noMundo, temNome)
	if contem(t, PALAVRAS_ESGOTADO) then
		return true, 0
	end
	if contem(t, PALAVRAS_ENTREGA) or string.find(t, "%d:%d%d") then
		return nil
	end
	local q = string.match(t, "stock%s*:?%s*x?%s*(%d+)")
		or string.match(t, "estoque%s*:?%s*(%d+)")
		or string.match(t, "(%d+)%s*in stock")
		or string.match(t, "(%d+)%s*em estoque")
		or string.match(t, "(%d+)%s*left%f[%A]")
		or string.match(t, "(%d+)%s*remaining")
	-- contadores soltos só valem em placas do mundo (na tela seriam o inventário)
	if not q and noMundo then
		q = string.match(t, "^%s*x%s*(%d+)%s*$") or string.match(t, "^%s*(%d+)%s*x%s*$")
		if not q and temNome then
			q = string.match(t, "%f[%a]x%s*(%d+)%f[%D]") -- "Egg x5"
		end
		if not q and dica then
			q = string.match(t, "^%s*(%d+)%s*$") or string.match(t, "^%s*(%d+)%s*/%s*%d+%s*$")
		end
	end
	q = tonumber(q)
	if q then
		return q == 0, q
	end
	return nil
end

-- "04:30", "1:02:03", "58m", "12m 30s" -> segundos
local function lerDuracao(t)
	if string.find(t, "every", 1, true) or string.find(t, "a cada", 1, true) then
		return nil -- texto informativo, não é contagem
	end
	local h, m, s = string.match(t, "(%d+):(%d%d):(%d%d)")
	if h then
		return tonumber(h) * 3600 + tonumber(m) * 60 + tonumber(s)
	end
	m, s = string.match(t, "(%d+):(%d%d)")
	if m then
		return tonumber(m) * 60 + tonumber(s)
	end
	h = string.match(t, "(%d+)%s*h%f[%A]") or string.match(t, "(%d+)%s*hr")
		or string.match(t, "(%d+)%s*hour") or string.match(t, "(%d+)%s*hora")
	m = string.match(t, "(%d+)%s*m%f[%A]") or string.match(t, "(%d+)%s*min")
	s = string.match(t, "(%d+)%s*s%f[%A]") or string.match(t, "(%d+)%s*sec")
		or string.match(t, "(%d+)%s*seg")
	if not (h or m or s) then
		return nil
	end
	return (tonumber(h) or 0) * 3600 + (tonumber(m) or 0) * 60 + (tonumber(s) or 0)
end

local function lerPreco(t)
	local p = string.match(t, "%$%s*(%d[%d%.,]*[km]?)")
	if p then
		return "$" .. (string.gsub(p, "[%.,]+$", ""))
	end
	return nil
end

---------------------------------------------------------------------------
-- FUNÇÕES PRINCIPAIS: posição no jogo
---------------------------------------------------------------------------
-- "Pai" lógico: placa com Adornee pertence à peça onde ela aparece
local function pai(inst)
	if inst:IsA("BillboardGui") or inst:IsA("SurfaceGui") then
		return inst.Adornee or inst.Parent
	end
	return inst.Parent
end

local function ehRaiz(inst)
	return inst == nil or inst == workspace or inst == playerGui or inst == game
end

local MAX_NIVEIS = 60 -- trava contra ciclos estranhos de Adornee

local function posicao(inst)
	for _ = 1, MAX_NIVEIS do
		if ehRaiz(inst) then
			return nil
		elseif inst:IsA("BasePart") then
			return inst.Position
		elseif inst:IsA("Attachment") then
			return inst.WorldPosition
		elseif inst:IsA("Model") then
			return inst:GetPivot().Position
		end
		inst = pai(inst)
	end
	return nil
end

local function profundidade(inst)
	local n = 0
	while n < MAX_NIVEIS and not ehRaiz(inst) do
		n = n + 1
		inst = pai(inst)
	end
	return n
end

-- Retorna: ignorar?, está dentro do mercado? (olha os nomes dos ancestrais)
local function classificar(inst, naTela, nivel)
	nivel = nivel or 0
	if ehRaiz(inst) or nivel > MAX_NIVEIS then
		return false, false
	end
	local memo = naTela and classeTela or classeMundo
	local pronto = memo[inst]
	if pronto then
		return pronto[1], pronto[2]
	end
	local nome = string.lower(inst.Name)
	local ignoraPai, mercadoPai = classificar(pai(inst), naTela, nivel + 1)
	local ignorar, mercado
	if naTela then
		ignorar, mercado = ignoraPai or contem(nome, TELAS_FORA), false
	elseif mercadoPai or contem(nome, PASTAS_MERCADO) then
		ignorar, mercado = false, true -- estar no mercado vence qualquer exclusão
	else
		ignorar, mercado = ignoraPai or contem(nome, PASTAS_FORA), false
	end
	memo[inst] = { ignorar, mercado }
	return ignorar, mercado
end

-- Banca que não escreve o nome, mas tem um Model/Frame chamado "Egg", por exemplo
local function itemPorAncestral(inst)
	for _ = 1, 5 do
		inst = pai(inst)
		if ehRaiz(inst) then
			break
		end
		local id = apelidos[chave(inst.Name)]
		if id then
			return id, inst
		end
	end
	return nil
end

local function visivel(rotulo, camada)
	if not camada.Enabled or rotulo.TextTransparency >= 0.95 then
		return false
	end
	local atual = rotulo
	while atual and atual ~= camada do
		if atual:IsA("GuiObject") and not atual.Visible then
			return false
		end
		atual = atual.Parent
	end
	return true
end

---------------------------------------------------------------------------
-- FUNÇÕES PRINCIPAIS: coleta
---------------------------------------------------------------------------
-- Tudo o que dá para saber de um texto, calculado uma vez só
local function analisar(bruto)
	local a = analiseMemo[bruto]
	if a then
		return a
	end
	local t = limpar(bruto)
	local k = chave(bruto)
	a = {
		t = t, chave = k, id = apelidos[k],
		esgotado = contem(t, PALAVRAS_ESGOTADO), entrega = contem(t, PALAVRAS_ENTREGA),
		compra = contem(t, PALAVRAS_COMPRA), digitos = string.find(t, "%d") ~= nil,
		seg = lerDuracao(t), preco = lerPreco(t), estoque = {},
	}
	if analiseTamanho >= 4000 then
		analiseMemo, analiseTamanho = {}, 0
	end
	analiseMemo[bruto], analiseTamanho = a, analiseTamanho + 1
	return a
end

local function estoqueDe(a, nomeRotulo, noMundo)
	local n = string.lower(nomeRotulo)
	local dica = string.find(n, "stock", 1, true) or string.find(n, "qty", 1, true)
		or string.find(n, "quant", 1, true)
	local k = (noMundo and 1 or 0) + (a.id and 2 or 0) + (dica and 4 or 0)
	local e = a.estoque[k]
	if not e then
		local esg, q = lerEstoque(a.t, dica ~= nil, noMundo, a.id ~= nil)
		e = { esg = esg, q = q }
		a.estoque[k] = e
	end
	return e
end

-- estoque e preço escritos no próprio botão de compra; retorna se achou algo
-- (botão desativado só vale quando diz "esgotado"; quantidades dele podem estar velhas)
local function sinaisDoPrompt(s, p, pos, mercado, objeto, acao, temNome)
	local gerou = false
	local esg, q = lerEstoque(objeto.t, false, true, temNome)
	if acao.esgotado then
		esg, q = true, 0
	end
	if not p.Enabled and not esg then
		esg, q = nil, nil
	end
	if esg ~= nil then
		table.insert(s.estoques, { esg = esg, q = q, no = p, pos = pos, mercado = mercado })
		gerou = true
	end
	local preco = objeto.preco or acao.preco
	if preco then
		table.insert(s.precos, { preco = preco, no = p })
		gerou = true
	end
	return gerou
end

local function lerPrompt(p, s)
	local textoObjeto, textoAcao = p.ObjectText, p.ActionText
	local velho = descartados[p]
	if velho and velho[1] == textoObjeto and velho[2] == textoAcao then
		return
	end
	local ignorar, mercado = classificar(p, false)
	local gerou = false
	if not ignorar then
		local objeto, acao = analisar(textoObjeto), analisar(textoAcao)
		local compra = p.Enabled and acao.compra
		local id, no = objeto.id or acao.id, p
		if not id then
			local idPai, noPai = itemPorAncestral(p)
			if idPai then
				id, no = idPai, noPai
			end
		end
		local nomeado = objeto.chave ~= ""
		local pos = (id or compra or not nomeado) and posicao(p) or nil

		if id then
			gerou = true
			-- botão desativado não prova que o item está à venda
			table.insert(s.nomes, { id = id, no = no, pos = pos, mercado = mercado and p.Enabled, compra = compra })
			sinaisDoPrompt(s, p, pos, mercado, objeto, acao, true)
		elseif not nomeado then -- "Sold Out" ou "Buy" sem nome: vale o item mais perto
			gerou = sinaisDoPrompt(s, p, pos, mercado, objeto, acao, false)
		elseif compra and pos then -- outro produto (prateleira, item de evento...)
			gerou = true
			table.insert(s.novos, { texto = textoObjeto, no = p, pos = pos, mercado = mercado,
				objeto = objeto, acao = acao })
		end
	end
	if not gerou then
		descartados[p] = { textoObjeto, textoAcao }
	end
end

local function lerRotulo(r, s)
	local bruto = r.Text
	if descartados[r] == bruto then
		return
	end
	local a = analisar(bruto)
	if not (a.id or a.esgotado or a.entrega or a.seg or a.preco or a.digitos) then
		descartados[r] = bruto
		return
	end
	local camada = r:FindFirstAncestorWhichIsA("LayerCollector")
	if not camada then
		return
	end
	local naTela = camada:IsA("ScreenGui")
	local ignorar, mercado = classificar(r, naTela)
	local est = estoqueDe(a, r.Name, not naTela)
	local falaEntrega = a.entrega or contem(string.lower(r.Name), PALAVRAS_ENTREGA)
	local temPreco = a.preco ~= nil and (a.id ~= nil or mercado or naTela)
	if ignorar or not (a.id or est.esg ~= nil or a.seg or falaEntrega or temPreco) then
		descartados[r] = bruto
		return
	end

	local visto = visivel(r, camada)
	if naTela and not visto then
		return
	end
	local pos = nil
	if not naTela then
		pos = posicao(pai(camada))
	end

	-- o nome identifica o item mesmo escondido; estoque e tempo só valem se visíveis
	if a.id then
		table.insert(s.nomes, { id = a.id, no = r, pos = pos, mercado = mercado, tela = naTela })
	end
	if temPreco then
		table.insert(s.precos, { preco = a.preco, no = r })
	end
	if not visto then
		return
	end
	if est.esg ~= nil then
		table.insert(s.estoques, { esg = est.esg, q = est.q, no = r, pos = pos, mercado = mercado, tela = naTela })
	end
	if a.seg then
		table.insert(s.tempos, { seg = a.seg, no = r, camada = camada, pos = pos, tela = naTela, proprio = falaEntrega })
	end
	if falaEntrega or contem(string.lower(camada.Name), PALAVRAS_ENTREGA) then
		s.camadasEntrega[camada] = true
	end

	if not a.id and (est.esg ~= nil or a.seg or temPreco) then
		local idPai, noPai = itemPorAncestral(r)
		if idPai then
			table.insert(s.nomes, { id = idPai, no = noPai, pos = pos, mercado = mercado, tela = naTela })
		end
	end
end

-- itens vendidos que não estão no catálogo (ex.: eventos sazonais)
local function descobrirNovos(s)
	for _, novo in ipairs(s.novos) do
		local perto = novo.mercado
		for _, n in ipairs(s.nomes) do
			if perto then
				break
			end
			perto = n.pos ~= nil and (n.pos - novo.pos).Magnitude <= CONFIG.DIST_ITEM_NOVO
		end
		local k = novo.objeto.chave
		local serve = perto and #k >= 3 and #k <= 30
		for _, padrao in ipairs(NAO_INGREDIENTE) do
			if serve and string.find(k, padrao) then
				serve = false
			end
		end
		if serve then
			local nome = string.gsub(novo.texto, "<[^>]*>", "")
			nome = string.gsub(nome, "%$%s*[%d%.,]+%a?", "")
			nome = string.gsub(nome, "x%s*%d+", "")
			nome = string.gsub(nome, "^%s+", "")
			nome = string.gsub(nome, "[%s%p]+$", "")
			local id = apelidos[k] or registrarItem(nome, nil, "Novo no mercado")
			apelidos[k] = id
			table.insert(s.nomes, { id = id, no = novo.no, pos = novo.pos, mercado = novo.mercado, compra = true })
			sinaisDoPrompt(s, novo.no, novo.pos, novo.mercado, novo.objeto, novo.acao, true)
		end
	end
end

-- Junta nomes, placas de estoque, preços e placas de entrega em um resultado por item
local function coletar()
	local s = { nomes = {}, estoques = {}, tempos = {}, precos = {}, novos = {}, camadasEntrega = {} }

	for obj, ehPrompt in pairs(rastreados) do
		if not obj.Parent then
			rastreados[obj] = nil
		elseif ehPrompt then
			lerPrompt(obj, s)
		else
			lerRotulo(obj, s)
		end
	end
	descobrirNovos(s)

	-- índice: quais itens existem dentro de cada Model/Frame
	local dentro = {}
	local res = {}
	for _, n in ipairs(s.nomes) do
		local r = res[n.id]
		if not r then
			r = { posicoes = {} }
			res[n.id] = r
		end
		if n.pos then
			table.insert(r.posicoes, n.pos)
		end
		r.compra = r.compra or n.compra
		r.noMundo = r.noMundo or not n.tela
		r.mercado = r.mercado or n.mercado
		r.forte = r.forte or n.mercado

		local atual = n.no
		for _ = 1, MAX_NIVEIS do
			if ehRaiz(atual) then
				break
			end
			local d = dentro[atual]
			if not d then
				d = { ids = {}, n = 0 }
				dentro[atual] = d
			end
			if not d.ids[n.id] then
				d.ids[n.id] = true
				d.n = d.n + 1
			end
			atual = pai(atual)
		end
	end

	local function escopo(no)
		for _ = 1, MAX_NIVEIS do
			if ehRaiz(no) then
				break
			end
			if dentro[no] then
				return no, dentro[no]
			end
			no = pai(no)
		end
		return nil
	end

	local function distancia(id, pos)
		local menor = math.huge
		if pos then
			for _, p in ipairs(res[id].posicoes) do
				menor = math.min(menor, (p - pos).Magnitude)
			end
		end
		return menor
	end

	-- quais itens uma placa de estoque descreve
	local function donos(sinal)
		local _, d = escopo(sinal.no)
		if d and d.n == 1 then
			return { (next(d.ids)) }
		end
		local melhor, menor = nil, CONFIG.DIST_PLACA
		for id in pairs(res) do
			local dist = distancia(id, sinal.pos)
			if dist <= menor then
				melhor, menor = id, dist
			end
		end
		if melhor then
			return { melhor }
		end
		local todos = {}
		if d and d.n <= 6 and sinal.esg then -- banca inteira esgotada
			for id in pairs(d.ids) do
				table.insert(todos, id)
			end
		end
		return todos
	end

	for _, e in ipairs(s.estoques) do
		for _, id in ipairs(donos(e)) do
			local r = res[id]
			if e.mercado and not r.doMercado then
				r.esg, r.q, r.doMercado = nil, nil, true -- placa do mercado vale mais
			end
			local loja = e.mercado or e.tela or r.mercado or r.compra
			if (e.mercado or not r.doMercado) and (e.esg or loja) then
				r.forte = r.forte or e.mercado or e.tela
				if e.esg then
					r.esg, r.q = true, 0
				elseif not r.esg then
					r.esg, r.q = false, r.q or e.q
				end
			end
		end
	end

	-- preço só vale se estiver no mesmo Model/Frame do item (nada de "pegar o do vizinho")
	for _, p in ipairs(s.precos) do
		local _, d = escopo(p.no)
		if d and d.n == 1 then
			local r = res[(next(d.ids))]
			r.preco = r.preco or p.preco
		end
	end

	-- placa de entrega: a da própria banca vence; empate, a mais próxima
	local entregas = {}
	for _, t in ipairs(s.tempos) do
		if t.proprio or s.camadasEntrega[t.camada] then
			local no, d = escopo(t.no)
			table.insert(entregas, { t = t, d = d, prof = no and profundidade(no) or 0 })
		end
	end

	for id, r in pairs(res) do
		local melhor, melhorProf, melhorDist = nil, -1, math.huge
		for _, e in ipairs(entregas) do
			local dist = distancia(id, e.t.pos)
			local vale
			if e.t.tela then
				vale = e.d ~= nil and e.d.ids[id] -- janela de loja: vale para os itens dela
			elseif dist < math.huge then
				vale = dist <= CONFIG.DIST_ENTREGA and (e.d == nil or e.d.ids[id] ~= nil)
			else
				vale = e.d ~= nil and e.d.ids[id] and e.d.n <= 6 -- sem posição: só pela estrutura
			end
			if vale and (e.prof > melhorProf or (e.prof == melhorProf and dist < melhorDist)) then
				melhor, melhorProf, melhorDist = e.t, e.prof, dist
			end
		end
		r.seg = melhor and melhor.seg

		if r.esg then
			r.status = "esgotado"
		elseif r.q and r.q > 0 then
			r.status = "disponivel"
		elseif r.compra or r.mercado then
			r.status = "disponivel" -- à venda e sem aviso de esgotado
		elseif r.noMundo then
			r.status = "sem info"
		end -- só na tela e sem estoque: não é leitura
	end

	return res
end

local function atualizarCache(lidos, agora)
	for id, r in pairs(lidos) do
		local c = r.status and cache[id]
		if r.status and not c then
			c = {}
			cache[id] = c
		end
		-- leitura fraca (fora do mercado) não apaga uma leitura feita no mercado
		if c and (r.forte or not c.forte) then
			c.forte = c.forte or r.forte
			c.preco = r.preco or c.preco
			if r.status == "esgotado" and c.status ~= "esgotado" then
				c.fim, c.segLido = nil, nil
			end
			if r.status ~= "sem info" or not c.status then
				c.status, c.q, c.vistoEm = r.status, r.q, agora
			end
			-- só ressincroniza quando a placa muda; parada, a contagem local continua
			if r.seg and (r.seg ~= c.segLido or not c.fim) then
				c.fim, c.segLido = agora + r.seg, r.seg
			end
		end
	end
end

---------------------------------------------------------------------------
-- FUNÇÕES PRINCIPAIS: interface
---------------------------------------------------------------------------
local antiga = playerGui:FindFirstChild(CONFIG.NOME)
if antiga then
	antiga:Destroy()
end

local function criar(classe, props, destino)
	local obj = Instance.new(classe)
	for k, v in pairs(props) do
		obj[k] = v
	end
	obj.Parent = destino
	return obj
end

local function texto(destino, props)
	local base = {
		BackgroundTransparency = 1, BorderSizePixel = 0, Font = Enum.Font.GothamMedium, TextColor3 = CORES.giz,
		TextSize = 14, TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd, Text = "",
	}
	for k, v in pairs(props) do
		base[k] = v
	end
	return criar("TextLabel", base, destino)
end

local function botao(destino, rotulo, props)
	local base = {
		Text = rotulo, Font = Enum.Font.GothamBold, TextSize = 12, TextColor3 = CORES.giz,
		BackgroundColor3 = CORES.linha, BorderSizePixel = 0,
	}
	for k, v in pairs(props) do
		base[k] = v
	end
	local b = criar("TextButton", base, destino)
	criar("UICorner", { CornerRadius = UDim.new(0, 8) }, b)
	return b
end

local tela = criar("ScreenGui", {
	Name = CONFIG.NOME, ResetOnSpawn = false, DisplayOrder = 100,
	ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
}, playerGui)

local janela = criar("Frame", {
	Name = "Janela", AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
	BackgroundColor3 = CORES.lousa, BorderSizePixel = 0, Active = true,
}, tela)
criar("UICorner", { CornerRadius = UDim.new(0, 12) }, janela)

local cabecalho = criar("Frame", {
	Size = UDim2.new(1, 0, 0, 36), BackgroundTransparency = 1, BorderSizePixel = 0, Active = true,
}, janela)
texto(cabecalho, {
	Text = "🥐 Mercado da Bakery", Font = Enum.Font.FredokaOne, TextSize = 19,
	Position = UDim2.fromOffset(12, 0), Size = UDim2.new(1, -96, 1, 0),
})
local bMinimizar = botao(cabecalho, "–", { Position = UDim2.new(1, -76, 0, 4), Size = UDim2.fromOffset(30, 28) })
local bFechar = botao(cabecalho, "X", { Position = UDim2.new(1, -40, 0, 4), Size = UDim2.fromOffset(30, 28) })

-- faixa xadrez azul, como o botão Market do jogo
local faixa = criar("Frame", {
	Position = UDim2.fromOffset(0, 36), Size = UDim2.new(1, 0, 0, 8),
	BackgroundColor3 = CORES.azulClaro, BorderSizePixel = 0, ClipsDescendants = true,
}, janela)
for i = 0, 57 do
	criar("Frame", {
		Position = UDim2.fromOffset(i * 8, (i % 2) * 4), Size = UDim2.fromOffset(8, 4),
		BackgroundColor3 = CORES.azul, BorderSizePixel = 0,
	}, faixa)
end

local resumo = texto(janela, {
	Name = "Resumo", Position = UDim2.fromOffset(12, 48), Size = UDim2.new(1, -24, 0, 16),
	Font = Enum.Font.GothamBold, TextSize = 12,
})
local aviso = texto(janela, {
	Name = "Aviso", Position = UDim2.fromOffset(12, 64), Size = UDim2.new(1, -24, 0, 16),
	TextColor3 = CORES.manteiga, TextSize = 12,
})

local abas = {}
local function criarAba(nome, rotulo, x, largura)
	abas[nome] = botao(janela, rotulo, {
		Name = "Aba_" .. nome, Position = UDim2.new(x, 8, 0, 84), Size = UDim2.new(largura, -10, 0, 26),
	})
end
criarAba("tudo", "Tudo", 0, 0.18)
criarAba("disponiveis", "Disponíveis", 0.18, 0.28)
criarAba("esgotados", "Esgotados", 0.46, 0.26)
criarAba("diagnostico", "Diagnóstico", 0.72, 0.27)

local colunas = criar("Frame", {
	Position = UDim2.fromOffset(8, 114), Size = UDim2.new(1, -24, 0, 14),
	BackgroundTransparency = 1, BorderSizePixel = 0,
}, janela)
local estiloColuna = { TextColor3 = CORES.apagado, TextSize = 11, Size = UDim2.fromScale(0.3, 1) }
local function coluna(rotulo, posicaoX, alinhamento)
	local t = texto(colunas, estiloColuna)
	t.Text, t.Position, t.TextXAlignment = rotulo, posicaoX, alinhamento
	return t
end
coluna("Ingrediente", UDim2.fromOffset(8, 0), Enum.TextXAlignment.Left)
coluna("Estoque", UDim2.fromScale(0.52, 0), Enum.TextXAlignment.Left)
coluna("Volta em", UDim2.new(0.7, -8, 0, 0), Enum.TextXAlignment.Right)

local function criarRolagem(nome, topo, altura)
	return criar("ScrollingFrame", {
		Name = nome, Position = UDim2.fromOffset(8, topo), Size = UDim2.new(1, -16, 1, altura),
		BackgroundTransparency = 1, BorderSizePixel = 0, ScrollBarThickness = 4,
		CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y,
		ScrollingDirection = Enum.ScrollingDirection.Y,
	}, janela)
end

local lista = criarRolagem("Lista", 130, -150)
criar("UIListLayout", { Padding = UDim.new(0, 3), SortOrder = Enum.SortOrder.LayoutOrder }, lista)

local areaDiag = criarRolagem("Diagnostico", 114, -134)
areaDiag.Visible = false
local caixaDiag = criar("TextBox", {
	Size = UDim2.new(1, -8, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = CORES.linha,
	BorderSizePixel = 0, TextColor3 = CORES.giz, Font = Enum.Font.Code, TextSize = 11, Text = "",
	MultiLine = true, ClearTextOnFocus = false, TextWrapped = true,
	TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top,
}, areaDiag)

texto(janela, {
	Text = "* à venda e sem aviso de esgotado", Position = UDim2.new(0, 12, 1, -18),
	Size = UDim2.new(1, -24, 0, 14), TextColor3 = CORES.apagado, TextSize = 11,
})

local bAbrir = botao(tela, "🥐", {
	Name = "Abrir", Position = UDim2.new(0, 10, 0.5, -24), Size = UDim2.fromOffset(48, 48),
	TextSize = 24, BackgroundColor3 = CORES.azul, Visible = false,
})

local function criarLinha(item)
	local f = criar("Frame", {
		Name = "Linha_" .. item.id, Size = UDim2.new(1, -8, 0, 38),
		BackgroundColor3 = CORES.linha, BorderSizePixel = 0,
	}, lista)
	criar("UICorner", { CornerRadius = UDim.new(0, 8) }, f)
	local l = {
		frame = f,
		nome = texto(f, { Name = "Nome", Text = item.pt, Position = UDim2.fromOffset(8, 3),
			Size = UDim2.new(0.52, -12, 0, 18), Font = Enum.Font.GothamBold }),
		sub = texto(f, { Name = "Sub", Position = UDim2.fromOffset(8, 21),
			Size = UDim2.new(0.52, -12, 0, 14), TextColor3 = CORES.apagado, TextSize = 11 }),
		estado = texto(f, { Name = "Estado", Position = UDim2.fromScale(0.52, 0),
			Size = UDim2.fromScale(0.24, 1), TextSize = 13 }),
		tempo = texto(f, { Name = "Tempo", Position = UDim2.new(0.76, 0, 0, 0),
			Size = UDim2.new(0.24, -8, 1, 0), Font = Enum.Font.GothamBold,
			TextXAlignment = Enum.TextXAlignment.Right }),
	}
	linhas[item.id] = l
	return l
end

local function relogio(seg)
	seg = math.max(0, math.ceil(seg - 0.01))
	if seg >= 3600 then
		return string.format("%dh %02dm", math.floor(seg / 3600), math.floor(seg % 3600 / 60))
	end
	return string.format("%02d:%02d", math.floor(seg / 60), seg % 60)
end

local function idade(seg)
	if seg < 60 then
		return "lido há " .. math.floor(seg) .. " s"
	end
	return "lido há " .. math.floor(seg / 60) .. " min"
end

local function desenhar(agora)
	local ordem = {}
	local disponiveis, esgotados, semLeitura = 0, 0, 0
	local proximo, proximoNome, zerados = math.huge, nil, 0

	for _, item in ipairs(itens) do
		local c = cache[item.id]
		local grupo, resta = 3, math.huge
		if c and c.status == "esgotado" then
			grupo, esgotados = 1, esgotados + 1
			if c.fim then
				resta = c.fim - agora
				if resta > 0 and resta < proximo then
					proximo, proximoNome = resta, item.pt
				elseif resta <= 0 then
					zerados = zerados + 1
				end
			end
		elseif c and c.status == "disponivel" then
			grupo, disponiveis = 2, disponiveis + 1
		else
			semLeitura = semLeitura + 1
		end
		table.insert(ordem, { item = item, c = c, grupo = grupo, resta = resta })
	end

	-- esgotados primeiro (o que volta antes no topo), depois disponíveis
	table.sort(ordem, function(a, b)
		if a.grupo ~= b.grupo then
			return a.grupo < b.grupo
		elseif a.resta ~= b.resta then
			return a.resta < b.resta
		end
		return a.item.ordem < b.item.ordem
	end)

	for i, e in ipairs(ordem) do
		local c, item = e.c, e.item
		local l = linhas[item.id] or criarLinha(item)
		l.frame.LayoutOrder = i
		l.frame.Visible = filtro == "tudo"
			or (filtro == "esgotados" and e.grupo == 1)
			or (filtro == "disponiveis" and e.grupo == 2)

		local sub = item.nome .. ", " .. item.banca
		if c and c.preco then
			sub = sub .. ", " .. c.preco
		end
		if c and c.vistoEm and agora - c.vistoEm > 5 then
			sub = idade(agora - c.vistoEm) .. ", " .. sub
		end

		local estado, cor, tempo, corTempo = "Não lido", CORES.apagado, "", CORES.apagado
		if e.grupo == 1 then
			estado, cor = "Esgotado", CORES.vermelho
			if not c.fim then
				tempo = "sem placa"
			elseif e.resta > 0 then
				tempo, corTempo = relogio(e.resta), CORES.manteiga
			elseif agora - c.vistoEm <= 3 then
				tempo = "chegando"
			else
				tempo = "já voltou?"
			end
		elseif e.grupo == 2 then
			estado, cor, tempo = c.q and ("Tem " .. c.q) or "Disponível*", CORES.verde, "—"
		elseif c then
			estado = "Sem info"
		end

		l.sub.Text = sub
		l.estado.Text, l.estado.TextColor3 = estado, cor
		l.tempo.Text, l.tempo.TextColor3 = tempo, corTempo
	end

	resumo.Text = string.format("Disponíveis %d, esgotados %d, sem leitura %d",
		disponiveis, esgotados, semLeitura)
	if proximoNome then
		aviso.Text = "Próxima volta: " .. proximoNome .. " em " .. relogio(proximo)
	elseif disponiveis + esgotados == 0 then
		aviso.Text = "Vá ao Market (botão azul) para ler as bancas."
	elseif esgotados == 0 then
		aviso.Text = "Nada esgotado nas bancas lidas."
	elseif zerados > 0 then
		aviso.Text = "A contagem zerou: confira no Market."
	else
		aviso.Text = "Sem contagem: chegue perto da placa de entrega."
	end
end

-- Texto para ajustar o script à estrutura real do jogo
local function diagnostico()
	local saida = { "DIAGNÓSTICO Mercado da Bakery - PlaceId " .. tostring(game.PlaceId) }
	local grupos = { mercado = {}, outros = {}, ignorados = {} }

	for obj in pairs(rastreados) do
		local bruto, camada, marcas = nil, nil, ""
		if obj:IsA("ProximityPrompt") then
			bruto = obj.ObjectText .. " | " .. obj.ActionText
			marcas = obj.Enabled and "" or " [desativado]"
		else
			bruto = obj.Text
			camada = obj:FindFirstAncestorWhichIsA("LayerCollector")
			marcas = (camada and not visivel(obj, camada)) and " [oculto]" or ""
		end
		local t = limpar(bruto)
		local naTela = camada ~= nil and camada:IsA("ScreenGui")
		local ignorar, mercado = classificar(obj, naTela)
		local interessa = apelidos[chave(t)] or contem(t, PALAVRAS_ENTREGA)
			or contem(t, PALAVRAS_ESGOTADO) or string.find(t, "stock", 1, true)
		if (mercado and t ~= "") or interessa then
			local grupo = (ignorar and "ignorados") or (mercado and "mercado") or "outros"
			table.insert(grupos[grupo], obj:GetFullName() .. " = " .. (string.gsub(bruto, "\n", " / ")) .. marcas)
		end
	end

	local titulos = { mercado = "[Dentro do mercado]", outros = "[Fora do mercado]",
		ignorados = "[Ignorados de propósito: despensa, inventário, forno...]" }
	local limites = { mercado = 120, outros = 40, ignorados = 25 }
	for _, nome in ipairs({ "mercado", "outros", "ignorados" }) do
		table.sort(grupos[nome])
		table.insert(saida, titulos[nome] .. " " .. #grupos[nome])
		for i = 1, math.min(#grupos[nome], limites[nome]) do
			table.insert(saida, grupos[nome][i])
		end
	end

	table.insert(saida, "[Leitura atual]")
	local agora = workspace:GetServerTimeNow()
	for _, item in ipairs(itens) do
		local c = cache[item.id]
		if c then
			table.insert(saida, string.format("%s: %s, qtd %s, volta em %s", item.id, c.status,
				tostring(c.q), c.fim and relogio(c.fim - agora) or "-"))
		end
	end

	table.insert(saida, "[Objetos cujo NOME fala de estoque ou entrega]")
	local nomes = {}
	for _, raiz in ipairs({ workspace, playerGui }) do
		for _, inst in ipairs(raiz:GetDescendants()) do
			if not inst:IsDescendantOf(tela)
				and contem(string.lower(inst.Name), { "stock", "soldout", "sold_out", "restock", "delivery", "esgotado" }) then
				local estado = ""
				if inst:IsA("GuiObject") then
					estado = inst.Visible and " [visível]" or " [oculto]"
				elseif inst:IsA("LayerCollector") then
					estado = inst.Enabled and " [ativo]" or " [desativado]"
				end
				table.insert(nomes, inst.ClassName .. " " .. inst:GetFullName() .. estado)
			end
		end
	end
	table.sort(nomes)
	for i = 1, math.min(#nomes, 40) do
		table.insert(saida, nomes[i])
	end

	table.insert(saida, "[Dados replicados com stock/delivery/market]")
	local achados = 0
	for _, inst in ipairs(ReplicatedStorage:GetDescendants()) do
		if not (inst:IsA("RemoteEvent") or inst:IsA("RemoteFunction")) then
			local partes = {}
			for k, v in pairs(inst:GetAttributes()) do
				table.insert(partes, k .. "=" .. tostring(v))
			end
			if inst:IsA("ValueBase") then
				table.insert(partes, "Value=" .. tostring(inst.Value))
			end
			local tudo = string.lower(inst:GetFullName() .. " " .. table.concat(partes, " "))
			if #partes > 0 and contem(tudo, { "stock", "delivery", "market", "ingredient" }) then
				table.insert(saida, inst:GetFullName() .. " {" .. table.concat(partes, ", ") .. "}")
				achados = achados + 1
				if achados >= 40 then
					break
				end
			end
		end
	end

	for _, linha in ipairs(saida) do
		print(linha) -- cópia completa no console (F9)
	end
	local completo = table.concat(saida, "\n")
	if #completo > 15000 then
		completo = string.sub(completo, 1, 15000)
		completo = string.match(completo, "^(.*)\n") or completo -- não corta no meio de uma linha
	end
	return completo
end

local ultimaLimpeza = 0
local function atualizar()
	local agora = workspace:GetServerTimeNow()
	if agora - ultimaLimpeza > 30 then
		ultimaLimpeza = agora
		limparMemos() -- nomes de pastas podem mudar; reavalia de vez em quando
	end
	atualizarCache(coletar(), agora)
	desenhar(agora)
end

local function escolherAba(nome)
	local diag = nome == "diagnostico"
	if not diag then
		filtro = nome
	end
	lista.Visible, colunas.Visible, areaDiag.Visible = not diag, not diag, diag
	for outro, b in pairs(abas) do
		b.BackgroundColor3 = (outro == nome) and CORES.azul or CORES.linha
	end
	if diag then
		caixaDiag.Text = diagnostico()
	else
		desenhar(workspace:GetServerTimeNow())
	end
end

local function encerrar()
	for _, c in ipairs(conexoes) do
		c:Disconnect()
	end
	conexoes = {}
	tela:Destroy()
end

local function rastrear(obj)
	if (obj:IsA("TextLabel") or obj:IsA("TextButton") or obj:IsA("ProximityPrompt"))
		and not obj:IsDescendantOf(tela) then
		rastreados[obj] = obj:IsA("ProximityPrompt")
	end
end

---------------------------------------------------------------------------
-- EVENTOS
---------------------------------------------------------------------------
local function conectar(evento, funcao)
	table.insert(conexoes, evento:Connect(funcao))
end

local function ajustarTamanho()
	local camera = workspace.CurrentCamera
	local v = camera and camera.ViewportSize or Vector2.new(800, 600)
	janela.Size = UDim2.fromOffset(math.clamp(v.X - 24, 290, 440), math.clamp(v.Y - 70, 240, 480))
end

-- arrastar pelo título (mouse e toque)
local arrasto, inicioToque, inicioJanela = nil, nil, nil
conectar(cabecalho.InputBegan, function(input)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		arrasto, inicioToque, inicioJanela = input, input.Position, janela.Position
	end
end)
conectar(UserInputService.InputChanged, function(input)
	if arrasto and (input == arrasto or input.UserInputType == Enum.UserInputType.MouseMovement) then
		local d = input.Position - inicioToque
		janela.Position = UDim2.new(inicioJanela.X.Scale, inicioJanela.X.Offset + d.X,
			inicioJanela.Y.Scale, inicioJanela.Y.Offset + d.Y)
	end
end)
conectar(UserInputService.InputEnded, function(input)
	if input == arrasto or input.UserInputType == Enum.UserInputType.MouseButton1 then
		arrasto = nil
	end
end)

for nome, b in pairs(abas) do
	conectar(b.Activated, function()
		escolherAba(nome)
	end)
end
conectar(bMinimizar.Activated, function()
	janela.Visible, bAbrir.Visible = false, true
end)
conectar(bAbrir.Activated, function()
	janela.Visible, bAbrir.Visible = true, false
end)
conectar(bFechar.Activated, encerrar)

if workspace.CurrentCamera then
	conectar(workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"), ajustarTamanho)
end

---------------------------------------------------------------------------
-- INICIALIZAÇÃO
---------------------------------------------------------------------------
for _, dados in ipairs(CATALOGO) do
	registrarItem(table.unpack(dados))
end

for _, raiz in ipairs({ workspace, playerGui }) do
	for _, obj in ipairs(raiz:GetDescendants()) do
		rastrear(obj)
	end
	conectar(raiz.DescendantAdded, rastrear)
	conectar(raiz.DescendantRemoving, function(obj)
		rastreados[obj] = nil
	end)
end

ajustarTamanho()
escolherAba("tudo")

task.spawn(function()
	local ultimoErro = nil
	while tela.Parent do
		local ok, erro = pcall(atualizar)
		if not ok and erro ~= ultimoErro then
			ultimoErro = erro
			warn("[MercadoBakery] " .. tostring(erro)) -- avisa uma vez por tipo de erro
		end
		task.wait(CONFIG.INTERVALO)
	end
	encerrar()
end)
