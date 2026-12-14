local addonName, core = ...

local isLoaded = (C_AddOns and C_AddOns.IsAddOnLoaded or IsAddOnLoaded)
if isLoaded and isLoaded("CommunityDKPForever") then
	core.AbortLoadForMigration = true
	local disable = (C_AddOns and C_AddOns.DisableAddOn or DisableAddOn)
	if disable then
		pcall(disable, "CommunityDKPForever")
	end

	local f = CreateFrame("Frame")
	f:RegisterEvent("PLAYER_ENTERING_WORLD")
	f:SetScript("OnEvent", function(self)
		self:UnregisterEvent("PLAYER_ENTERING_WORLD")
		local msg = "TouchinTips DKP imported your CommunityDKPForever data and disabled the old addon. Click Reload UI to finish setup."
		if DEFAULT_CHAT_FRAME and DEFAULT_CHAT_FRAME.AddMessage then
			DEFAULT_CHAT_FRAME:AddMessage("|cffff6600TouchinTips DKP:|r " .. msg)
		elseif print then
			print("|cffff6600TouchinTips DKP:|r " .. msg)
		end
		if StaticPopupDialogs and StaticPopup_Show then
			StaticPopupDialogs["TTDKP_MIGRATE_RELOAD"] = {
				text = msg,
				button1 = RELOADUI or "Reload UI",
				button2 = CANCEL or "Cancel",
				OnAccept = function()
					if ReloadUI then ReloadUI() end
				end,
				timeout = 0,
				whileDead = true,
				hideOnEscape = true,
				preferredIndex = 3,
			}
			StaticPopup_Show("TTDKP_MIGRATE_RELOAD")
		end
	end)
end
