local HttpService = game:GetService("HttpService")
local ServerStorage = game:GetService("ServerStorage")
local ScriptEditorService = game:GetService("ScriptEditorService")

local BASE_URL = "http://127.0.0.1:41920"
local EXEC_URL = BASE_URL .. "/exec"
local POLL_URL = BASE_URL .. "/poll?id="
local PING_URL = BASE_URL .. "/ping"
local AUTH_TOKEN = "roblox-ps-bridge"
local POLL_INTERVAL = 0.02
local MIN_RENDER_INTERVAL = 0.05

local SCRIPT_NAME = "PowerShell_Terminal"
local PROMPT_PREFIX = "--> "
local DEFAULT_CWD = "C:\\WINDOWS\\System32"
local MAX_TERMINAL_LINES = 400

local isUpdating = false
local isExecuting = false
local currentCwd = DEFAULT_CWD
local terminalScript: Script? = nil
local docChangeConnection: RBXScriptConnection? = nil

local toolbar = plugin:CreateToolbar("PS Terminal")
local toggleButton = toolbar:CreateButton(
	"TogglePSTerminal",
	"Opens the PowerShell terminal script window and checks the server connection.",
	"",
	"PowerShell"
)
toggleButton.ClickableWhenViewportHidden = true

local function trim(str: string): string
	return (str:gsub("\r", ""):match("^%s*(.-)%s*$") or "")
end

local function escapeBlockComment(str: string): string
	local escaped = str
	while string.find(escaped, "%]%]") do
		escaped = (string.gsub(escaped, "%]%]", "] ]"))
	end
	return escaped
end

local function getPrompt(cwd: string?): string
	local path = if cwd and cwd ~= "" then cwd else currentCwd
	return PROMPT_PREFIX .. "PS " .. path .. "> "
end

local function extractCommandFromLine(line: string): (boolean, string)
	local afterArrow = line:match("^%s*%-%->%s*(.*)$")
	if not afterArrow then
		return false, ""
	end

	local psCmd = afterArrow:match("^PS%s+[^>]+>%s*(.*)$")
	if psCmd ~= nil then
		return true, trim(psCmd)
	end

	return true, trim(afterArrow)
end

local function trimTerminalLines(source: string, maxLines: number): string
	if maxLines <= 0 or source == "" then
		return source
	end

	local lines = string.split(source, "\n")
	if #lines <= maxLines then
		return source
	end

	local cutIndex = #lines - maxLines + 1
	local inBlockComment = false
	for i = 1, cutIndex - 1 do
		if lines[i] == "--[[" then
			inBlockComment = true
		elseif lines[i] == "]]" then
			inBlockComment = false
		end
	end

	while cutIndex <= #lines do
		if inBlockComment then
			if lines[cutIndex] == "]]" then
				inBlockComment = false
				cutIndex += 1
			elseif (#lines - cutIndex + 1) >= maxLines and cutIndex < #lines then
				cutIndex += 1
			else
				break
			end
		else
			break
		end
	end

	local resultLines: { string } = {}
	if inBlockComment then
		table.insert(resultLines, "--[[")
	end
	for i = cutIndex, #lines do
		table.insert(resultLines, lines[i])
	end

	return table.concat(resultLines, "\n")
end

local function setSourceAfterBase(targetScript: Script, baseSource: string, tailText: string)
	isUpdating = true

	local ok, err = pcall(function()
		ScriptEditorService:UpdateSourceAsync(targetScript, function(): string
			local combined: string
			if baseSource == "" then
				combined = tailText
			elseif tailText == "" then
				combined = baseSource
			else
				combined = baseSource .. "\n" .. tailText
			end
			return trimTerminalLines(combined, MAX_TERMINAL_LINES)
		end)
	end)

	if not ok then
		warn("[PS Terminal] Failed to update document:", err)
	end

	task.defer(function()
		isUpdating = false
	end)
end

local function buildCleanBaseSource(rawSource: string): string
	local normalized = rawSource:gsub("\r\n", "\n"):gsub("[%s\n]+$", "")
	if normalized == "" then
		return ""
	end

	local lines = string.split(normalized, "\n")
	local lastIdx = #lines
	local isPrompt, cmd = extractCommandFromLine(lines[lastIdx])
	if isPrompt then
		local psPrefix = lines[lastIdx]:match("^%s*%-%->%s*(PS%s+[^>]+>)")
		if psPrefix then
			lines[lastIdx] = PROMPT_PREFIX .. psPrefix .. " " .. cmd
		else
			lines[lastIdx] = PROMPT_PREFIX .. cmd
		end
		normalized = table.concat(lines, "\n")
	end

	return normalized
end

local function appendToTerminal(targetScript: Script, textToAppend: string)
	isUpdating = true

	local ok, err = pcall(function()
		ScriptEditorService:UpdateSourceAsync(targetScript, function(oldSource: string): string
			local normalized = oldSource:gsub("\r\n", "\n")
			normalized = normalized:gsub("[%s\n]+$", "")

			if normalized == "" then
				return trimTerminalLines(textToAppend, MAX_TERMINAL_LINES)
			end

			local lines = string.split(normalized, "\n")
			local lastIdx = #lines
			local isPrompt, cmd = extractCommandFromLine(lines[lastIdx])
			if isPrompt then
				local psPrefix = lines[lastIdx]:match("^%s*%-%->%s*(PS%s+[^>]+>)")
				if psPrefix then
					lines[lastIdx] = PROMPT_PREFIX .. psPrefix .. " " .. cmd
				else
					lines[lastIdx] = PROMPT_PREFIX .. cmd
				end
				normalized = table.concat(lines, "\n")
			end

			return trimTerminalLines(normalized .. "\n" .. textToAppend, MAX_TERMINAL_LINES)
		end)
	end)

	if not ok then
		warn("[PS Terminal] Failed to update document:", err)
	end

	task.defer(function()
		isUpdating = false
	end)
end

local function moveCursorToEnd(document: ScriptDocument)
	pcall(function()
		local lineCount = document:GetLineCount()
		local lastLine = document:GetLine(lineCount)
		document:ForceSetSelectionAsync(lineCount, #lastLine + 1)
	end)
end

type HttpResponse = {
	Success: boolean,
	StatusCode: number,
	StatusMessage: string,
	Headers: { [string]: string },
	Body: string,
}

local function checkServerConnection(): (boolean, string)
	local ok, result = pcall(function(): HttpResponse
		return HttpService:RequestAsync({
			Url = PING_URL,
			Method = "GET",
			Headers = {
				["X-Auth-Token"] = AUTH_TOKEN,
			},
		}) :: HttpResponse
	end)

	if not ok then
		return false, "Unable to connect to server: " .. tostring(result)
	end

	local response = result :: HttpResponse
	if response.Success then
		local decodeOk, decoded = pcall(function(): unknown
			return HttpService:JSONDecode(response.Body)
		end)
		if decodeOk and type(decoded) == "table" then
			local decodedMap = decoded :: { [string]: unknown }
			if type(decodedMap.cwd) == "string" and decodedMap.cwd ~= "" then
				currentCwd = decodedMap.cwd
			end
		end
		return true, "Connection successful (HTTP " .. tostring(response.StatusCode) .. ")"
	else
		return false, "Server response error (HTTP " .. tostring(response.StatusCode) .. "): " .. tostring(response.StatusMessage)
	end
end

local function executeCommandAsync(targetScript: Script, document: ScriptDocument, command: string)
	if isExecuting then
		appendToTerminal(
			targetScript,
			"--[[\n[Wait] Previous command is still running.\n]]\n" .. getPrompt()
		)
		moveCursorToEnd(document)
		return
	end

	isExecuting = true
	local baseSource = buildCleanBaseSource(document:GetText())
	setSourceAfterBase(targetScript, baseSource, "")

	task.spawn(function()
		local ok, resultOrErr = pcall(function(): HttpResponse
			local payload = HttpService:JSONEncode({
				command = command,
				async = true,
			})

			return HttpService:RequestAsync({
				Url = EXEC_URL,
				Method = "POST",
				Headers = {
					["Content-Type"] = "application/json",
					["X-Auth-Token"] = AUTH_TOKEN,
				},
				Body = payload,
			}) :: HttpResponse
		end)

		local function buildContent(outText: unknown, errText: unknown): string
			local parts: { string } = {}
			if type(outText) == "string" and outText ~= "" then
				table.insert(parts, (outText:gsub("\r\n", "\n"):gsub("\n+$", "")))
			end
			if type(errText) == "string" and errText ~= "" then
				table.insert(parts, "[Error] " .. (errText:gsub("\r\n", "\n"):gsub("\n+$", "")))
			end
			return table.concat(parts, "\n")
		end

		if not ok then
			setSourceAfterBase(
				targetScript,
				baseSource,
				"--[[\n[Request Error] " .. escapeBlockComment(tostring(resultOrErr)) .. "\n]]\n" .. getPrompt()
			)
			moveCursorToEnd(document)
			isExecuting = false
			return
		end

		local startResp = resultOrErr :: HttpResponse
		if not startResp.Success then
			setSourceAfterBase(
				targetScript,
				baseSource,
				"--[[\n"
					.. escapeBlockComment(
						string.format("[HTTP %d] %s", startResp.StatusCode, tostring(startResp.Body or startResp.StatusMessage))
					)
					.. "\n]]\n"
					.. getPrompt()
			)
			moveCursorToEnd(document)
			isExecuting = false
			return
		end

		local decodeOk, startData = pcall(function(): unknown
			return HttpService:JSONDecode(startResp.Body)
		end)

		if not decodeOk or type(startData) ~= "table" or type((startData :: { [string]: unknown }).job_id) ~= "string" then
			setSourceAfterBase(
				targetScript,
				baseSource,
				"--[[\n[JSON Error] Failed to parse job start response: " .. escapeBlockComment(tostring(startResp.Body)) .. "\n]]\n" .. getPrompt()
			)
			moveCursorToEnd(document)
			isExecuting = false
			return
		end

		local startMap = startData :: { [string]: unknown }
		if type(startMap.cwd) == "string" and startMap.cwd ~= "" then
			currentCwd = startMap.cwd
		end

		if startMap.done == true then
			local immediateContent = buildContent(startMap.output, startMap.error)
			if immediateContent == "" then
				setSourceAfterBase(targetScript, baseSource, getPrompt())
			else
				setSourceAfterBase(
					targetScript,
					baseSource,
					"--[[\n" .. escapeBlockComment(immediateContent) .. "\n]]\n" .. getPrompt()
				)
			end
			moveCursorToEnd(document)
			isExecuting = false
			return
		end

		local jobId = startMap.job_id :: string
		local lastRenderedContent: string? = nil
		local lastRenderTime = 0
		local lastSeq = 0

		while true do
			local pollOk, pollResOrErr = pcall(function(): HttpResponse
				return HttpService:RequestAsync({
					Url = POLL_URL .. HttpService:UrlEncode(jobId) .. "&since=" .. tostring(lastSeq),
					Method = "GET",
					Headers = {
						["X-Auth-Token"] = AUTH_TOKEN,
					},
				}) :: HttpResponse
			end)

			if not pollOk then
				setSourceAfterBase(
					targetScript,
					baseSource,
					"--[[\n[Poll Error] " .. escapeBlockComment(tostring(pollResOrErr)) .. "\n]]\n" .. getPrompt()
				)
				break
			end

			local pollResp = pollResOrErr :: HttpResponse
			if not pollResp.Success then
				setSourceAfterBase(
					targetScript,
					baseSource,
					"--[[\n[HTTP " .. tostring(pollResp.StatusCode) .. "] " .. escapeBlockComment(tostring(pollResp.Body)) .. "\n]]\n" .. getPrompt()
				)
				break
			end

			local pDecodeOk, pData = pcall(function(): unknown
				return HttpService:JSONDecode(pollResp.Body)
			end)
			if not pDecodeOk or type(pData) ~= "table" then
				task.wait(POLL_INTERVAL)
				continue
			end

			local pMap = pData :: { [string]: unknown }
			if type(pMap.cwd) == "string" and pMap.cwd ~= "" then
				currentCwd = pMap.cwd
			end
			if type(pMap.seq) == "number" then
				lastSeq = pMap.seq
			end

			local content = buildContent(pMap.output, pMap.error)
			local isDone = pMap.done == true

			if isDone then
				if content == "" then
					setSourceAfterBase(targetScript, baseSource, getPrompt())
				else
					setSourceAfterBase(
						targetScript,
						baseSource,
						"--[[\n" .. escapeBlockComment(content) .. "\n]]\n" .. getPrompt()
					)
				end
				break
			elseif content ~= "" and content ~= lastRenderedContent then
				local now = os.clock()
				if now - lastRenderTime >= MIN_RENDER_INTERVAL then
					lastRenderedContent = content
					lastRenderTime = now
					setSourceAfterBase(
						targetScript,
						baseSource,
						"--[[\n" .. escapeBlockComment(content) .. "\n]]"
					)
					moveCursorToEnd(document)
				end
			end

			task.wait(POLL_INTERVAL)
		end

		moveCursorToEnd(document)
		isExecuting = false
	end)
end
local function bindDocumentListener()
	if docChangeConnection then
		return
	end

	docChangeConnection = ScriptEditorService.TextDocumentDidChange:Connect(function(document: ScriptDocument, changes: { any })
		if isUpdating then
			return
		end

		local currentScript = terminalScript
		if not currentScript or document:GetScript() ~= currentScript then
			return
		end

		local hasNewline = false
		for _, change in ipairs(changes) do
			local text = change.text
			if type(text) == "string" and string.find(text, "\n", 1, true) then
				hasNewline = true
				break
			end
		end

		if not hasNewline then
			return
		end

		local fullText = document:GetText():gsub("\r\n", "\n")
		local lines = string.split(fullText, "\n")

		if #lines < 2 then
			return
		end

		local lastLine = lines[#lines]
		local prevLine = lines[#lines - 1]

		if lastLine:match("^%s*$") then
			local isPrompt, command = extractCommandFromLine(prevLine)
			if not isPrompt then
				return
			end

			if command == "" then
				appendToTerminal(currentScript, getPrompt())
				moveCursorToEnd(document)
				return
			end

			if command:lower() == "exit" then
				isUpdating = true
				pcall(function()
					ScriptEditorService:UpdateSourceAsync(currentScript, function(): string
						return ""
					end)
				end)
				task.defer(function()
					isUpdating = false
				end)
				pcall(function()
					document:CloseAsync()
				end)
				return
			end

			executeCommandAsync(currentScript, document, command)
		end
	end)
end

local function openTerminal()
	local connected, statusMsg = checkServerConnection()

	local existing = ServerStorage:FindFirstChild(SCRIPT_NAME)
	local targetScript: Script

	if existing and existing:IsA("Script") then
		targetScript = existing
	else
		local newScript = Instance.new("Script")
		newScript.Name = SCRIPT_NAME
		newScript.Enabled = false
		newScript.Parent = ServerStorage
		targetScript = newScript
	end

	terminalScript = targetScript
	bindDocumentListener()

	local currentSource = trim(targetScript.Source)
	if currentSource == "" then
		local banner = table.concat({
			"--[[",
			"Windows PowerShell 5.1",
			"Copyright (C) Microsoft Corporation. All rights reserved.",
			"",
			"]]",
			getPrompt(),
		}, "\n")
		isUpdating = true
		targetScript.Source = banner
		task.defer(function()
			isUpdating = false
		end)
	elseif not connected then
		appendToTerminal(
			targetScript,
			"--[[\n[Warning] " .. escapeBlockComment(statusMsg) .. "\n]]\n" .. getPrompt()
		)
	end

	local openOk, openErr = ScriptEditorService:OpenScriptDocumentAsync(targetScript)
	if not openOk then
		warn("[PS Terminal] Failed to open script editor:", openErr)
	else
		local doc = ScriptEditorService:FindScriptDocument(targetScript)
		if doc then
			moveCursorToEnd(doc)
		end
	end
end

toggleButton.Click:Connect(openTerminal)

plugin.Unloading:Connect(function()
	if docChangeConnection then
		docChangeConnection:Disconnect()
		docChangeConnection = nil
	end
end)

