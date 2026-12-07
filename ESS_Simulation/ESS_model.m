function R = ESS_model(T, battery, multi, cfg)
% Producer battery and inverter dispatch model
% Purpose      Calculate grid exchange and battery state for each quarter-hour
%              from AC and DC PV generation and household electricity demand.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Call R = ESS_model(T, battery, multi, cfg) from ESS_simulation.m
%              or the community storage sizing script. Keep this function in
%              ESS_Simulation with Battery_model.m and MultiPlus_model.m on the path.
% Input        T contains Time, pv_ac_in_kWh, pv_ac_out_kWh, pv_dc_corrected_kWh
%              and load_kWh. Pass the battery and MultiPlus model parameters in
%              battery and multi. cfg supplies the initial SoC and AC power limits.
% Output       R contains quarter-hour grid import and export, battery charge
%              and discharge, stored energy, SoC, losses and curtailed DC PV.
%              It also records binding limits and energy-balance residuals.
% Conventions  Inputs are interval energies in kWh on the UTC quarter-hour grid.
%              Grid import, MultiPlus AC absorption and battery charging are
%              positive. DC PV is the charge-controller output at the DC bus.
% Quality      Check the AC, DC, converter, battery and system energy balances
%              in each interval. Enforce the battery and converter limits and
%              account for auxiliary demand through the effective MultiPlus model.
% AI support   AI tools assisted with restructuring and documenting the model.

%% 1. Input checks and preparation
n = height(T);
assert(n>0,'Empty simulation input.');
required = {'pv_ac_in_kWh','pv_ac_out_kWh','pv_dc_corrected_kWh','load_kWh'};
assert(all(ismember(required,T.Properties.VariableNames)) && isdatetime(T.Time) && ...
    ~any(isnat(T.Time)), 'Expected quarter-hour timestamps and the four PV/load series.');
assert(all(seconds(diff(T.Time))==900),'Input must be a continuous 15-minute grid.');
dt = 0.25;
scale = 1000/dt;
X = [T.pv_ac_in_kWh,T.pv_ac_out_kWh,T.pv_dc_corrected_kWh,T.load_kWh];
assert(size(X,2)==4 && all(isfinite(X(:)) & X(:)>=0),'Invalid PV or demand input.');
validateattributes(cfg.initialSOC_pct,{'numeric'},{'scalar','finite','>=',0,'<=',100});
validateattributes(cfg.multiACChargeMax_W,{'numeric'},{'scalar','finite','positive'});
validateattributes(cfg.multiACDischargeMax_W,{'numeric'},{'scalar','finite','positive'});
assert(battery.SeparateStandby_W==0,'Baseline assumes no separate battery standby.');
acPV = scale*(X(:,1)+X(:,2));
dcPV = scale*X(:,3);
loadW = scale*X(:,4);
% Limits refer to NET AC conversion, not the AC pass-through current.
pACmin = -cfg.multiACDischargeMax_W;
pACmax = cfg.multiACChargeMax_W;
pDCmin = MultiPlus_model(pACmin,multi,'ac_to_dc');
pDCmax = MultiPlus_model(pACmax,multi,'ac_to_dc');
assert(pDCmin<0&&pDCmax>=0,'AC limits must support energized converter operation.');

%% 2. Self-consumption dispatch target
% AC balance: Grid + AC PV = Load + MultiPlus AC.
% Target zero net grid; saturate the converter target first.
pACtarget = min(max(acPV-loadW,pACmin),pACmax);
pDCtarget = MultiPlus_model(pACtarget,multi,'ac_to_dc');
pBatRequest = pDCtarget+dcPV;
E = zeros(n+1,1);
E(1) = battery.Capacity_kWh*cfg.initialSOC_pct/100;
pBat = zeros(n,1); batteryLoss = zeros(n,1);
pDCused = zeros(n,1); curtailed = zeros(n,1);

%% 3. Sequential battery state and feasible DC bus flow
for k=1:n
    [next,pBat(k),batteryLoss(k)] = Battery_model(E(k),pBatRequest(k),dt,battery);
    % Only remove floating point roundoff at physical bounds.
    assert(next>=-1e-10&&next<=battery.Capacity_kWh+1e-10,'Battery state outside physical limits.');
    E(k+1) = min(max(next,0),battery.Capacity_kWh);
    % Excess DC PV can be curtailed when charging is limited and the
    % inverter cannot deliver all remaining PV to the AC side.
    pDCused(k) = min(dcPV(k),max(0,pBat(k)-pDCmin));
    curtailed(k) = dcPV(k)-pDCused(k);
end
pMultiDC = pBat-pDCused;
[pMultiAC,pMultiLoss,outside] = MultiPlus_model(pMultiDC,multi,'dc_to_ac');
pGrid = loadW+pMultiAC-acPV;

%% 4. Energy flows and conservation checks
R = table(T.Time,'VariableNames',{'Time'});
R.pv_ac_in_kWh = X(:,1);
R.pv_ac_out_kWh = X(:,2);
R.pv_dc_available_kWh = X(:,3);
R.pv_dc_used_kWh = pDCused/scale;
R.pv_dc_curtailed_kWh = curtailed/scale;
R.load_kWh = X(:,4);
R.grid_net_kWh = pGrid/scale;
R.grid_import_kWh = max(pGrid,0)/scale;
R.grid_export_kWh = max(-pGrid,0)/scale;
R.multi_ac_kWh = pMultiAC/scale;
R.multi_dc_kWh = pMultiDC/scale;
R.multi_loss_kWh = pMultiLoss/scale;
R.battery_charge_kWh = max(pBat,0)/scale;
R.battery_discharge_kWh = max(-pBat,0)/scale;
R.battery_loss_kWh = batteryLoss;
R.battery_start_kWh = E(1:end-1);
R.battery_end_kWh = E(2:end);
R.battery_delta_kWh = diff(E);
R.soc_start_pct = nan(n,1); R.soc_end_pct = nan(n,1);
if battery.Capacity_kWh>0
    R.soc_start_pct = 100*R.battery_start_kWh/battery.Capacity_kWh;
    R.soc_end_pct = 100*R.battery_end_kWh/battery.Capacity_kWh;
end
R.soc_mean_pct = (R.soc_start_pct+R.soc_end_pct)/2;
R.multi_ac_W = pMultiAC; R.multi_dc_W = pMultiDC;
R.battery_request_W = pBatRequest; R.battery_W = pBat;
R.grid_W = pGrid;
R.BatteryLimited = abs(pBat-pBatRequest)>1e-5;
R.MultiPlusLimited = abs(acPV-loadW-pACtarget)>1e-5 | ...
    pMultiAC<=pACmin+1e-5 | pMultiAC>=pACmax-1e-5;
R.MultiPlusOutsideFit = outside;
R.DCPVCurtailed = curtailed>1e-5;
R.ACResidual_kWh = R.grid_net_kWh+X(:,1)+X(:,2)-X(:,4)-R.multi_ac_kWh;
R.DCResidual_kWh = R.multi_dc_kWh+R.pv_dc_used_kWh-pBat/scale;
R.ConverterResidual_kWh = R.multi_ac_kWh-R.multi_dc_kWh-R.multi_loss_kWh;
R.BatteryResidual_kWh = R.battery_delta_kWh-pBat/scale+R.battery_loss_kWh;
R.SystemResidual_kWh = R.grid_net_kWh+sum(X(:,1:3),2)-R.load_kWh ...
    -R.pv_dc_curtailed_kWh-R.multi_loss_kWh-R.battery_loss_kWh-R.battery_delta_kWh;
res = R{:,{'ACResidual_kWh','DCResidual_kWh','ConverterResidual_kWh', ...
    'BatteryResidual_kWh','SystemResidual_kWh'}};
assert(all(isfinite(res(:)))&&max(abs(res(:)))<1e-7,'Energy balance failed.');
assert(all(pMultiAC>=pACmin-1e-4 & pMultiAC<=pACmax+1e-4),'AC conversion limit failed.');
assert(all(pMultiDC>=pDCmin-1e-4 & pMultiDC<=pDCmax+1e-4),'DC conversion limit failed.');
assert(all(R.multi_loss_kWh>=-1e-10 & batteryLoss>=-1e-10),'Negative physical losses.');
assert(all(pDCused>=0 & pDCused<=dcPV),'Invalid PV curtailment.');
assert(all(pBat<=battery.ChargePowerMax_W+1e-6 & ...
    pBat>=-battery.DischargePowerMax_W-1e-6),'Battery power limit failed.');
end
