%% Battery model identification
% Purpose      Estimate effective battery charge and discharge efficiencies
%              from measured terminal energy and changes in state of charge.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Place both battery files in Battery_Modelling. Run this script
%              after V6 VRM_API_preprocessing.m. Section 1 controls the input
%              file, fitting periods, assumptions, plots and file export.
% Input        VRM_Preprocessing/api_results/VRM_API_preprocessed.mat contains
%              native battery voltage, current, power and SoC in measurements.
%              API15 supplies the firmware-update flag on the UTC quarter grid.
% Output       battery_results/Battery_model_parameters.mat contains SelectedModel
%              for the ESS simulation. Battery_identification_results.mat stores
%              replay windows, evaluation tables and model checks. Chapter 4
%              reads thesis_results/Battery_model_identification.csv as Battery.
% Conventions  Battery-terminal power is positive during charging. State of
%              charge (SoC) is in percent. SoC errors are in percentage points.
%              Fit and evaluation use the observed DC-terminal boundary.
% Quality      Integrate each direction separately between valid native samples.
%              Fit on complete training windows within the configured SoC range
%              and without suspected SoC jumps. Compare against ideal and
%              symmetric reference efficiencies. The later test period was
%              examined during earlier development.
% Reference    Khatib and Elmenreich (2016), Modeling of Photovoltaic Systems
%              Using MATLAB: Simplified Green Codes, sections 4.1-4.2.
% Datasheet    Battery-Box Premium LVS, EN V1.0, 26 June 2024 (reference benchmark).
%              https://bydbatterybox.com/uploads/downloads/BBOX_LVS_Datasheet_EN_V1.0_240626_L-668f94bd814fd.pdf
% API manual   https://vrm-api-docs.victronenergy.com/
% AI support   AI tools assisted with restructuring, documenting quality rules,
%              checking the two-file workflow and exporting thesis results.
clearvars; clc; close all;

%% 1. Configure identification and select the preprocessed VRM data
cfg.selectFilesAgain = false; % true opens the MAT-file picker in MATLAB Desktop
cfg.capacityReference_kWh = 24; % assumed internal energy scale, not a capacity test
cfg.chargeCapacityReference_Ah = 6*78.2; % used only for SoC jump detection
cfg.roundTripReference = 0.95; % manufacturer benchmark, symmetric for comparison
cfg.validationStart = datetime(2026,9,29,'TimeZone','UTC');
cfg.testStart = datetime(2026,10,27,'TimeZone','UTC');
cfg.fitHours = 6;
cfg.windowHours = [0.25 1 6 24 168 720];
cfg.validStep_s = [50 70];
cfg.endpointTolerance_s = 35;
cfg.fitSOC_pct = [2 98];
cfg.socJumpThreshold_pp = 2;
cfg.minFitWindows = 20;
cfg.maxLossCoefficients = [0.15; 0.20]; % [1-etaCh; 1/etaDis-1]
% Operational defaults, NOT identified battery ratings or dispatch policy.
cfg.socMin_pct = 10;
cfg.socMax_pct = 100;
cfg.chargePowerMax_W = 12000;
cfg.dischargePowerMax_W = 12000;
cfg.makePlots = true;
cfg.savePlots = true;
cfg.writeCSV = true;           % Detailed tables in battery_results.
cfg.writeThesisResults = true; % Chapter 4 export is independent of diagnostic CSVs.
cfg.thesisResultsFolder = 'thesis_results';
root = fileparts(mfilename('fullpath'));
assert(~isempty(root),'Save script in Battery_Modelling before running.');
projectFolder = fileparts(root);
relativeSource = fullfile('VRM_Preprocessing','api_results','VRM_API_preprocessed.mat');
source = fullfile(projectFolder,relativeSource);
out = fullfile(root,'battery_results');
if cfg.selectFilesAgain
    assert(usejava('desktop'),'Manual file selection requires MATLAB Desktop.');
    initialFolder = fileparts(source);
    if ~isfolder(initialFolder), initialFolder = projectFolder; end
    [file,folder] = uigetfile('*.mat','Select the V6 preprocessed VRM MAT', ...
        fullfile(initialFolder,'VRM_API_preprocessed.mat'));
    if isequal(file,0), fprintf('Battery identification cancelled.\n'); return; end
    source = fullfile(folder,file);
end
assert(isfile(source),'Run V6 VRM_API_preprocessing.m first. Missing %s',source);
assert(isfile(fullfile(root,'Battery_model.m')),'Place Battery_model.m beside this script.');
addpath(root);
assert(cfg.validationStart<cfg.testStart,'Validation must begin before testing.');
validateattributes(cfg.capacityReference_kWh,{'numeric'},{'scalar','finite','positive'});
validateattributes(cfg.chargeCapacityReference_Ah,{'numeric'},{'scalar','finite','positive'});
validateattributes(cfg.roundTripReference,{'numeric'},{'scalar','>',0,'<=',1});
validateattributes(cfg.windowHours,{'numeric'},{'row','nonempty','finite','positive'});
assert(ismember(cfg.fitHours,cfg.windowHours) && numel(unique(cfg.windowHours))==numel(cfg.windowHours), ...
    'List each replay duration once and include cfg.fitHours in cfg.windowHours.');
fprintf('VRM stage input: %s\n',source);
S = load(source,'measurements','API15','Metadata');
assert(isfield(S,'Metadata') && isfield(S.Metadata,'VRMRunID') && ...
    isfield(S,'measurements') && istable(S.measurements) && ~isempty(S.measurements), ...
    'Select the unified V6 MAT produced by VRM_API_preprocessing.m with native Graph measurements.');
assert(isfield(S,'API15') && istable(S.API15) && ~isempty(S.API15), ...
    'The V6 VRM file must contain the quarter-hour API15 table.');
vrmRunID = S.Metadata.VRMRunID;
M = S.measurements; A = S.API15; clear S
required = {'Time','bat_V','bat_A','bat_dc_W','bat_soc_pct'};
missing = setdiff(required,M.Properties.VariableNames,'stable');
assert(isempty(missing),'Missing native battery channels: %s',strjoin(missing,', '));
assert(ismember('Time',A.Properties.VariableNames) && isdatetime(A.Time) && ...
    isdatetime(M.Time) && ~isempty(M.Time.TimeZone) && ~isempty(A.Time.TimeZone), ...
    'Expected time-zone-aware timestamps in measurements and API15.');
M.Time.TimeZone = 'UTC'; A.Time.TimeZone = 'UTC';
t = posixtime(M.Time); at = posixtime(A.Time);
assert(numel(t)>2 && all(isfinite(t)) && all(diff(t)>0), ...
    'Native battery timestamps must be valid and strictly increasing.');
assert(all(isfinite(at)) && all(diff(at)==900) && all(mod(at,900)==0), ...
    'API15 must use consecutive UTC quarter-hour starts.');

%% 2. Integrate terminal energy and flag suspect SoC steps
% Sign convention: positive = charging. Retain both gross directions.
p = M.bat_dc_W(:); i = M.bat_A(:); v = M.bat_V(:); soc = M.bat_soc_pct(:);
dt = diff(t); n = numel(t);
validElectrical = isfinite(p)&isfinite(i)&isfinite(v)&v>0;
validSOC = isfinite(soc)&soc>=0&soc<=100;
validStep = dt>=cfg.validStep_s(1)&dt<=cfg.validStep_s(2);
split = splitAt(M.Time,cfg);
firmwareUpdate = false(n,1);
if ismember('FirmwareRegime',A.Properties.VariableNames)
    [found,ix] = ismember(floor(t/900)*900,at);
    firmwareUpdate(found) = string(A.FirmwareRegime(ix(found)))=="Update_day_excluded";
end
pairElectrical = validStep&validElectrical(1:end-1)&validElectrical(2:end);
pairSOC = pairElectrical&validSOC(1:end-1)&validSOC(2:end);
pairSOC = pairSOC&split(1:end-1)==split(2:end);
pairSOC = pairSOC&~firmwareUpdate(1:end-1)&~firmwareUpdate(2:end);
[ep,en] = grossIntegral(p(1:end-1),p(2:end),dt/3600);
[qp,qn] = grossIntegral(i(1:end-1),i(2:end),dt/3600);
F = [ep/1000,en/1000,qp,qn,dt/3600];
F(~pairElectrical,:) = 0;
expectedSOC = 100*(F(:,3)-F(:,4))/cfg.chargeCapacityReference_Ah;
residualSOC = diff(soc)-expectedSOC;
suspectJump = pairSOC&abs(residualSOC)>cfg.socJumpThreshold_pp;
fprintf('Native samples: %d; valid electrical pairs: %d; suspected SoC jumps: %d.\n', ...
    n,nnz(pairElectrical),nnz(suspectJump));

%% 3. Form replay windows and select fitting data
% At each duration, use non-overlapping windows anchored on the UTC time grid.
% No imputation, SoC clipping or intermediate resetting during identification.
Windows = makeWindows(t,soc,F,pairSOC,suspectJump,split,cfg);
assert(~isempty(Windows),'No complete native windows.');
Windows.DeltaSOC_pp = Windows.SOCEnd_pct-Windows.SOCStart_pct;
Windows.Net_kWh = Windows.Charge_kWh-Windows.Discharge_kWh;
Windows.Clean = Windows.SuspectJumps==0&Windows.SOCMin_pct>=cfg.fitSOC_pct(1)& ...
    Windows.SOCMax_pct<=cfg.fitSOC_pct(2);
train = Windows.TargetHours==cfg.fitHours&Windows.Split=="Train"&Windows.Clean;
val = Windows.TargetHours==cfg.fitHours&Windows.Split=="Validation"&Windows.Clean;
assert(nnz(train)>=cfg.minFitWindows && any(val), ...
    'At %.2g h: %d clean training windows (minimum %d) and %d clean validation windows. Check native coverage and split dates.', ...
    cfg.fitHours,nnz(train),cfg.minFitWindows,nnz(val));

%% 4. Identify two constant effective efficiencies
% DeltaE = etaCh*Echarge - Edischarge/etaDis.
% Linear in loss coefficients c = [1-etaCh; 1/etaDis-1].
% Nonnegative bounded least squares; no nonlinear optimizer required.
D = [Windows.Charge_kWh,Windows.Discharge_kWh];
C = cfg.capacityReference_kWh;
y = Windows.Net_kWh-C*Windows.DeltaSOC_pp/100;
X = D(train,:);
scale = sqrt(sum(X.^2,1));
assert(all(scale>0)&&rank(X./scale)==2,'Both energy directions must be identifiable.');
c = boundedLS(X,y(train),cfg.maxLossCoefficients);
etaCh = 1-c(1); etaDis = 1/(1+c(2));
if any(c<=1e-8|c>=cfg.maxLossCoefficients-1e-8)
    warning('A fitted coefficient reached a constraint; review identification.');
end
etaRef = sqrt(cfg.roundTripReference);
labels = ["Ideal energy";"Manufacturer symmetric benchmark";"Constant efficiencies"];
coef = [0 0;1-etaRef 1/etaRef-1;c'];
Candidates = table(labels,1-coef(:,1),1./(1+coef(:,2)), ...
    (1-coef(:,1))./(1+coef(:,2)),repmat(C,3,1), ...
    'VariableNames',{'Model','EtaCharge','EtaDischarge','EtaRoundTrip','EnergyScale_kWh'});
% Columns correspond to the same three candidates in every comparison.
predictedChange = 100*(Windows.Net_kWh - D*coef')/C;
Candidates.ValidationMAE_pp = mean(abs(predictedChange(val,:)-Windows.DeltaSOC_pp(val)),1)';
FitAudit = table(nnz(train),nnz(val),rank(X./scale),cond(X./scale), ...
    any(c<=1e-8|c>=cfg.maxLossCoefficients-1e-8), ...
    'VariableNames',{'TrainWindows','ValidationWindows','Rank','NormalizedCondition','AtBound'});
disp(FitAudit); disp(Candidates);

%% 5. Evaluate endpoint SoC and energy errors over complete windows
% Every replay starts from measured SoC once. The endpoint is not clipped.
% Separate clean windows from all complete windows, including possible BMS resets.
Performance = table();
Predictions = Windows(:,{'Time','EndTime','TargetHours','Split','Clean', ...
    'SOCStart_pct','SOCEnd_pct','Charge_kWh','Discharge_kWh','DeltaSOC_pp'});
for k=1:3
    predicted = predictedChange(:,k);
    Predictions.(matlab.lang.makeValidName(labels(k))) = predicted;
    for h=cfg.windowHours
        for s=1:3
            for subset=["All complete","Clean"]
                z=Windows.TargetHours==h&Windows.Split==splitName(s);
                if subset=="Clean", z=z&Windows.Clean; end
                e=predicted(z)-Windows.DeltaSOC_pp(z);
                endpoints=Windows.SOCStart_pct(z)+predicted(z);
                Performance=[Performance;table(labels(k),h,splitName(s),subset, ...
                    nnz(z),mean(abs(e)),sqrt(mean(e.^2)),mean(e), ...
                    mean(abs(e))*C/100,mean(e)*C/100, ...
                    nnz(endpoints<0|endpoints>100), ...
                    'VariableNames',{'Model','Hours','Split','Subset','Windows', ...
                    'MAE_pp','RMSE_pp','Bias_pp','EndpointMAE_kWh', ...
                    'EndpointBias_kWh','OutsideSOCBounds'})]; %#ok<AGROW>
            end
        end
    end
end
disp(Performance(Performance.Split~="Train"&Performance.Subset=="All complete"& ...
    ismember(Performance.Hours,[cfg.fitHours 24 168 720]),:));
if any(Performance.Windows==0)
    fprintf('Replay groups without complete windows have no error estimate.\n');
end

%% 6. Set the simulation model and battery-sizing scenarios
% The production model uses the fitted directional efficiencies. The ideal and
% symmetric reference models provide benchmarks for the measured SoC changes.
% Standby is not separately identifiable and may affect effective efficiencies.
% No additional standby term is applied; not a claim of zero physical standby.
SelectedModel = struct('Type',"Constant efficiencies", ...
    'Capacity_kWh',C,'ReferenceCapacity_kWh',C, ...
    'EtaCharge',etaCh,'EtaDischarge',etaDis,'EtaRoundTrip',etaCh*etaDis, ...
    'SeparateStandby_W',0,'SOCMin_pct',cfg.socMin_pct, ...
    'SOCMax_pct',cfg.socMax_pct,'ChargePowerMax_W',cfg.chargePowerMax_W, ...
    'DischargePowerMax_W',cfg.dischargePowerMax_W);
% Sensitivity scenarios: preserve fitted baseline; use symmetric alternative
% splits of RTE as explicit assumptions, not identified directional values.
Scenario = ["Empirical baseline";"Intermediate";"Manufacturer benchmark";"Optimistic"];
EtaCharge = [etaCh;sqrt(.925);etaRef;sqrt(.98)];
EtaDischarge = [etaDis;sqrt(.925);etaRef;sqrt(.98)];
Sensitivity = table(Scenario,EtaCharge,EtaDischarge,EtaCharge.*EtaDischarge, ...
    'VariableNames',{'Scenario','EtaCharge','EtaDischarge','EtaRoundTrip'});
Metadata = struct('Source',relativeSource,'VRMInputFile',source,'VRMRunID',vrmRunID,'TimeZone','UTC', ...
    'Boundary','Battery DC terminals; no converter or external auxiliary losses', ...
    'CapacityBasis',sprintf('Assumed internal state scale %.6g kWh',C), ...
    'Standby','Unresolved physical standby; no independent term added to effective efficiencies', ...
    'PowerLimits',sprintf('Simulation limits: charge %.6g W and discharge %.6g W',cfg.chargePowerMax_W,cfg.dischargePowerMax_W), ...
    'Scaling','Efficiencies held constant across capacity scenarios; power limits set independently', ...
    'Validation','Chronological splits; previously reviewed test; strict native coverage', ...
    'Reference','Khatib and Elmenreich (2016), Wiley, ISBN 9781119118107, sections 4.1-4.2', ...
    'SignConvention','Positive terminal power charges the battery; negative discharges');
if cfg.selectFilesAgain, Metadata.Source = source; end
disp(SelectedModel); disp(Sensitivity);

%% 7. Check production function energy balance and constraints
ModelChecks = checkModel(SelectedModel);
disp(ModelChecks);
assert(all(ModelChecks.Passed),'Battery_model consistency check failed.');

%% 8. Publish model parameters, diagnostic tables and Chapter 4 results
ThesisMetrics = batteryThesisMetrics(M.Time,cfg,vrmRunID,validElectrical & validSOC, ...
    pairElectrical,suspectJump,Candidates,FitAudit,Performance,SelectedModel);
if ~isfolder(out), mkdir(out); end
save(fullfile(out,'Battery_identification_results.mat'),'SelectedModel','Metadata','cfg', ...
    'Candidates','FitAudit','Performance','Windows','Predictions','Sensitivity','ModelChecks','ThesisMetrics','-v7');
if cfg.writeCSV
    tables = {Candidates,FitAudit,Performance,Predictions,Sensitivity,ModelChecks};
    names = {'Candidates','FitAudit','Performance','Predictions','Sensitivity','ModelChecks'};
    for k=1:numel(tables)
        writetable(tables{k},fullfile(out,['Battery_Model_' names{k} '.csv']));
    end
end
% Publish the simulation input only after the fit and its model checks succeed.
temporaryMAT = [tempname(out) '.mat'];
try
    save(temporaryMAT,'SelectedModel','Metadata','cfg','Sensitivity','-v7');
    [ok,message] = movefile(temporaryMAT,fullfile(out,'Battery_model_parameters.mat'),'f');
    assert(ok,'Cannot publish battery parameters: %s',message);
catch err
    if isfile(temporaryMAT), delete(temporaryMAT); end
    rethrow(err);
end
if cfg.writeThesisResults
    publishThesisResults(ThesisMetrics,fullfile(projectFolder,cfg.thesisResultsFolder), ...
        'Battery_model_identification.csv');
end

%% 9. Diagnostic figures
if cfg.makePlots
    h=figure('Name','Battery model | identification'); tiledlayout(2,1);
    nexttile; hold on;
    scatter(Windows.DeltaSOC_pp(train),Predictions.ConstantEfficiencies(train),16,'.','DisplayName','Train');
    scatter(Windows.DeltaSOC_pp(val),Predictions.ConstantEfficiencies(val),16,'.','DisplayName','Validation');
    lim=[min(Windows.DeltaSOC_pp(train|val)),max(Windows.DeltaSOC_pp(train|val))];
    plot(lim,lim,'k--','DisplayName','Ideal agreement'); grid on; axis equal;
    xlabel('Measured SoC change [pp]'); ylabel('Predicted SoC change [pp]'); legend('Location','eastoutside');
    nexttile; bar(100*[Candidates.EtaCharge Candidates.EtaDischarge Candidates.EtaRoundTrip]);
    xticks(1:3); xticklabels(cellstr(labels)); xtickangle(15); ylabel('Efficiency [%]');
    legend('Charge','Discharge','Round-trip','Location','eastoutside'); grid on; ylim([min(80,floor(100*min([Candidates.EtaCharge;Candidates.EtaDischarge;Candidates.EtaRoundTrip]))) 101]);
    savePlot(h,out,'Battery_Model_identification',cfg);
    plotBatteryReplay(Predictions,Performance,labels,out,cfg);
end
fprintf('\nSelected effective efficiencies: charge %.4f%%, discharge %.4f%%, round-trip %.4f%%.\n', ...
    100*etaCh,100*etaDis,100*etaCh*etaDis);
fprintf('Parameters saved in %s\n',out);

%% Local functions
function split = splitAt(time,cfg)
    split = ones(numel(time),1);
    split(time>=cfg.validationStart) = 2;
    split(time>=cfg.testStart) = 3;
end

function name = splitName(index)
    names = ["Train","Validation","Test"];
    name = names(index);
end

function [positive,negative] = grossIntegral(startValue,endValue,hours)
% Integrate a linear segment. When the signal crosses zero the two triangles
% contribute separately to charged and discharged energy (or charge in Ah).
    net = hours.*(startValue+endValue)/2;
    positive = max(net,0);
    negative = max(-net,0);
    crossesZero = startValue.*endValue<0;
    a = startValue(crossesZero);
    b = endValue(crossesZero);
    factor = hours(crossesZero)./(2*(abs(a)+abs(b)));
    positive(crossesZero) = factor.*max(a,b).^2;
    negative(crossesZero) = factor.*min(a,b).^2;
end

function W = makeWindows(t,soc,F,valid,jump,split,cfg)
% Differences of cumulative sums give the elapsed time, energy and number
% of rejected steps between two native samples. A shared endpoint contributes
% no extra duration to the next window.
    totals = [zeros(1,size(F,2));cumsum(F,1)];
    invalidSteps = [0;cumsum(~valid)];
    jumpCount = [0;cumsum(jump)];
    byDuration = cell(numel(cfg.windowHours),1);
    for j=1:numel(cfg.windowHours)
        hours = cfg.windowHours(j);
        step = hours*3600;
        targets = (ceil(t(1)/step)*step:step:t(end))';
        if numel(targets)<2, continue; end
        ix = interp1(t,(1:numel(t))',targets,'nearest',NaN);
        nearBoundary = isfinite(ix);
        nearBoundary(nearBoundary) = abs(t(ix(nearBoundary))-targets(nearBoundary))<=cfg.endpointTolerance_s;
        rows = zeros(numel(ix)-1,12);
        count = 0;
        for k=1:numel(ix)-1
            if ~nearBoundary(k) || ~nearBoundary(k+1), continue; end
            first = ix(k); last = ix(k+1);
            if last<=first || invalidSteps(last)~=invalidSteps(first) || split(first)~=split(last)
                continue;
            end
            sums = totals(last,:)-totals(first,:);
            span = soc(first:last);
            count = count+1;
            rows(count,:) = [first,last,hours,split(first),soc(first),soc(last), ...
                min(span),max(span),sums(1:2),sums(5),jumpCount(last)-jumpCount(first)];
        end
        byDuration{j} = rows(1:count,:);
    end
    rows = vertcat(byDuration{:});
    if isempty(rows), W = table(); return; end
    Time = datetime(t(rows(:,1)),'ConvertFrom','posixtime','TimeZone','UTC');
    EndTime = datetime(t(rows(:,2)),'ConvertFrom','posixtime','TimeZone','UTC');
    Split = reshape(splitName(rows(:,4)),[],1);
    W = table(Time,EndTime,rows(:,3),Split,rows(:,5),rows(:,6),rows(:,7),rows(:,8), ...
        rows(:,9),rows(:,10),rows(:,11),rows(:,12),'VariableNames', ...
        {'Time','EndTime','TargetHours','Split','SOCStart_pct','SOCEnd_pct', ...
        'SOCMin_pct','SOCMax_pct','Charge_kWh','Discharge_kWh','ActualHours','SuspectJumps'});
end

function c=boundedLS(D,y,upper)
% Exact enumeration of the nine active sets for two bounded coefficients.
Z=D.*upper'; y=y(:); G=Z'*Z; g=Z'*y; best=Inf; c=zeros(2,1);
for k=0:8
    state=mod(floor(k./(3.^(0:1))),3)';
    free=find(state==0); fixed=find(state~=0); u=double(state==2);
    if ~isempty(free)
        rhs=g(free);
        if ~isempty(fixed), rhs=rhs-G(free,fixed)*u(fixed); end
        H=G(free,free);
        if rcond(H)<1e-12, u(free)=pinv(H)*rhs; else, u(free)=H\rhs; end
    end
    if any(~isfinite(u)|u< -1e-8|u>1+1e-8), continue; end
    u=min(1,max(0,u)); loss=sum((Z*u-y).^2);
    if loss<best, best=loss; c=u.*upper; end
end
assert(isfinite(best),'Bounded fit failed.');
end
function T = checkModel(m)
% Exercise the same public function used by ESS_simulation and the sizing runs.
    h = 0.25;
    low = m.Capacity_kWh*m.SOCMin_pct/100;
    high = m.Capacity_kWh*m.SOCMax_pct/100;
    mid = (low+high)/2;
    tol = 1e-9*max(1,m.Capacity_kWh);
    [E,P,loss,info] = Battery_model(mid,1000,h,m);
    chargeBalance = abs(E-mid-(P*h/1000-loss))<=tol && loss>=0 && ...
        (P>0)==(high>mid && m.ChargePowerMax_W>0) && abs(info.EnergyBalanceResidual_kWh)<=tol;
    [E,P,loss] = Battery_model(mid,-1000,h,m);
    dischargeBalance = abs(E-mid-(P*h/1000-loss))<=tol && loss>=0 && ...
        (P<0)==(mid>low && m.DischargePowerMax_W>0);
    [E,P,loss] = Battery_model(mid,0,h,m);
    idle = E==mid && P==0 && loss==0;
    [E,P] = Battery_model(high,1e5,h,m);
    full = abs(E-high)<=tol && P==0;
    [E,P] = Battery_model(low,-1e5,h,m);
    reserve = abs(E-low)<=tol && P==0;
    [E,P] = Battery_model(mid,1e6,h,m);
    chargeLimit = E<=high+tol && P<=m.ChargePowerMax_W+1e-7;
    [E,P] = Battery_model(mid,-1e6,h,m);
    dischargeLimit = E>=low-tol && -P<=m.DischargePowerMax_W+1e-7;
    [E,P] = Battery_model(0,-1000,h,m);
    belowReserve = E==0 && P==0;
    empty = m;
    empty.Capacity_kWh = 0;
    [E,P,loss] = Battery_model(0,1000,h,empty);
    zeroCapacity = E==0 && P==0 && loss==0;
    Test = ["Charging balance";"Discharging balance";"Idle";"Upper SoC limit"; ...
        "Lower SoC limit";"Charge power/capacity";"Discharge power/capacity"; ...
        "Below reserve: no artificial energy";"Zero capacity"];
    Passed = [chargeBalance;dischargeBalance;idle;full;reserve;chargeLimit; ...
        dischargeLimit;belowReserve;zeroCapacity];
    T = table(Test,Passed);
end

function plotBatteryReplay(predictions,performance,labels,out,cfg)
% Each test window starts at its own reported SoC. Plot endpoints individually.
    h = figure('Name','Battery model | replay','Color','w','WindowStyle','normal', ...
        'Units','centimeters','Position',[2 2 17 12]);
    layout = tiledlayout(h,2,1,'TileSpacing','compact','Padding','compact');
    endpoints = nexttile(layout); hold(endpoints,'on');
    errors = nexttile(layout);
    day = predictions(predictions.Split=="Test" & predictions.TargetHours==24,:);
    scores = performance(performance.Split=="Test" & performance.Subset=="All complete" ...
        & performance.Windows>0,:);
    scores = sortrows(scores,'Hours');

    names = ["Ideal battery","Symmetric benchmark","Fitted efficiencies"];
    colors = [0.72 0.32 0.04; 0.00 0.38 0.62; 0.06 0.46 0.30];
    markers = {'s','^','x'};
    handles = gobjects(1,4);
    handles(1) = plot(endpoints,day.EndTime,day.SOCEnd_pct,'ko','LineStyle','none', ...
        'MarkerSize',7,'LineWidth',1.2,'DisplayName','Reported SoC');
    for k=1:numel(labels)
        change = day.(matlab.lang.makeValidName(labels(k)));
        handles(k+1) = plot(endpoints,day.EndTime,day.SOCStart_pct+change, ...
            'LineStyle','none','Marker',markers{k},'Color',colors(k,:), ...
            'MarkerSize',5,'LineWidth',1.2,'DisplayName',names(k));
    end
    title(endpoints,'Final SoC of 24-hour test windows');
    ylabel(endpoints,'Final SoC [%]'); xlabel(endpoints,'Window end (UTC)');
    if isempty(day)
        axis(endpoints,'off');
        text(endpoints,0.5,0.5,'No complete 24-hour test windows','Units','normalized', ...
            'HorizontalAlignment','center');
    else
        xtickformat(endpoints,'dd MMM');
        grid(endpoints,'on');
    end
    plotEndpointErrors(errors,scores,labels,names,colors,markers);
    set(endpoints,'FontSize',10,'TickDir','out','Box','off');
    key = legend(endpoints,handles,'NumColumns',2,'Orientation','horizontal','Box','off');
    key.Layout.Tile = 'south';
    savePlot(h,out,'Battery_Model_replay',cfg);

    saveDurationPlot(scores,labels,names,colors,markers,'Test error by window duration', ...
        'Battery_Model_endpoint_error',out,cfg);
    % Match the clean-window rule used by the validation benchmark table.
    validation = performance(performance.Split=="Validation" & performance.Subset=="Clean" ...
        & performance.Windows>0,:);
    saveDurationPlot(sortrows(validation,'Hours'),labels,names,colors,markers, ...
        'Validation error by window duration','Battery_Model_validation_endpoint_error',out,cfg);
end

function saveDurationPlot(scores,labels,names,colors,markers,heading,fileName,out,cfg)
    h = figure('Name',heading,'Color','w','WindowStyle','normal', ...
        'Units','centimeters','Position',[2 2 17 9]);
    layout = tiledlayout(h,1,1,'TileSpacing','compact','Padding','compact');
    ax = nexttile(layout);
    curves = plotEndpointErrors(ax,scores,labels,names,colors,markers);
    title(ax,heading);
    if ~isempty(scores)
        key = legend(ax,curves,'NumColumns',3,'Orientation','horizontal','Box','off');
        key.Layout.Tile = 'south';
    end
    savePlot(h,out,fileName,cfg);
end

function curves = plotEndpointErrors(ax,scores,labels,names,colors,markers)
    styles = {'--',':','-'};
    hold(ax,'on');
    curves = gobjects(1,numel(labels));
    for k=1:numel(labels)
        rows = scores.Model==labels(k);
        curves(k) = plot(ax,scores.Hours(rows),scores.MAE_pp(rows),'Color',colors(k,:), ...
            'LineStyle',styles{k},'Marker',markers{k},'MarkerSize',5,'LineWidth',1.4, ...
            'DisplayName',names(k));
    end
    title(ax,'Endpoint error by window duration');
    ylabel(ax,'SoC MAE [pp]'); xlabel(ax,'Window duration [h]');
    set(ax,'FontSize',10,'TickDir','out','Box','off');
    if isempty(scores)
        axis(ax,'off');
        text(ax,0.5,0.5,'No qualifying windows','Units','normalized', ...
            'HorizontalAlignment','center');
    else
        durations = unique(scores.Hours);
        set(ax,'XScale','log','XTick',durations,'XTickLabel',compose('%g',durations));
        grid(ax,'on');
    end
end

function savePlot(h,out,name,cfg)
if cfg.savePlots
    savefig(h,fullfile(out,[name '.fig']));
    exportgraphics(h,fullfile(out,[name '.png']),'Resolution',300);
end
end

function T = batteryThesisMetrics(time,cfg,runID,paired,steps,jumps,candidates,audit,performance,model)
% One key per thesis value. Store counts separately from errors: a zero count
% means no qualifying windows; an unavailable error is displayed as NA.
    T = table('Size',[0 5],'VariableTypes',{'string','double','string','string','string'}, ...
        'VariableNames',{'Key','Value','Unit','Display','Context'});
    first = time(1);
    last = time(end)+milliseconds(1); % exclusive bound includes the final native timestamp
    boundaries = [first;min(max(cfg.validationStart,first),last); ...
        min(max(cfg.testStart,first),last);last];
    begin = first;
    finish = last;
    periodStart = strings(0,1);
    periodEnd = strings(0,1);
    add("VRMRunID",1,"identifier","%d",string(runID));
    addDate("NativeFirstUTC",first);
    addDate("NativeLastUTC",time(end));
    addDate("ValidationStartUTC",cfg.validationStart);
    addDate("TestStartUTC",cfg.testStart);
    add("NativeTimestamps",numel(time),"timestamps","%d","All native physical timestamps");
    add("NativePairedReadings",nnz(paired),"readings","%d","Valid battery voltage current terminal power and SoC");
    add("NativeMedianSeconds",median(seconds(diff(time))),"s","%g","Median native timestamp spacing");
    add("ValidElectricalSteps",nnz(steps),"intervals","%d","Adjacent electrical readings at the accepted cadence before SoC filtering");
    add("SuspectedSOCJumps",nnz(jumps),"intervals","%d","SoC change exceeds the current-based expectation by the configured tolerance");
    add("CapacityReferenceKWh",model.ReferenceCapacity_kWh,"kWh","%g","Assumed internal energy scale");
    add("ChargeCapacityReferenceAh",cfg.chargeCapacityReference_Ah,"Ah","%g","Nominal charge capacity used in the jump check");
    add("ManufacturerRoundTripPct",100*cfg.roundTripReference,"percent","%.2f","Configured round-trip benchmark");
    add("FitHours",cfg.fitHours,"h","%g","Duration used for fitting and candidate comparison");
    add("MinStepSeconds",cfg.validStep_s(1),"s","%g","Shortest accepted native sample spacing");
    add("MaxStepSeconds",cfg.validStep_s(2),"s","%g","Longest accepted native sample spacing");
    add("EndpointToleranceSeconds",cfg.endpointTolerance_s,"s","%g","Allowed distance from a window boundary");
    add("FitSOCMinPct",cfg.fitSOC_pct(1),"percent","%g","Minimum SoC in a clean window");
    add("FitSOCMaxPct",cfg.fitSOC_pct(2),"percent","%g","Maximum SoC in a clean window");
    add("SOCJumpThresholdPp",cfg.socJumpThreshold_pp,"pp","%g","Permitted deviation from current-based SoC change");
    begin = boundaries(1); finish = boundaries(2);
    add("EtaChargePct",100*model.EtaCharge,"percent","%.2f","Fitted terminal charging efficiency");
    add("EtaDischargePct",100*model.EtaDischarge,"percent","%.2f","Fitted terminal discharging efficiency");
    add("EtaRoundTripPct",100*model.EtaRoundTrip,"percent","%.2f","Product of fitted directional efficiencies");
    add("FitAtBound",double(audit.AtBound),"flag","%d","One or more fitted coefficients reached a configured bound");
    add("FitRank",audit.Rank,"rank","%d","Rank of the scaled two-column training matrix");
    add("FitCondition",audit.NormalizedCondition,"ratio","%.3g","Condition number of the scaled training matrix");

    % The clean fit-duration comparison uses identical windows for all candidates.
    periods = ["Train","Validation","Test"];
    keys = ["Ideal","Benchmark","Fitted"];
    for s=1:numel(periods)
        period = periods(s);
        begin = boundaries(s); finish = boundaries(s+1);
        rows = performance(performance.Split==period & performance.Hours==cfg.fitHours ...
            & performance.Subset=="Clean",:);
        add(period+"CleanWindows",rows.Windows(1),"windows","%d","Clean windows at the fitting duration");
        for k=1:height(candidates)
            row = rows(rows.Model==candidates.Model(k),:);
            add(keys(k)+period+"MAEPp",row.MAE_pp,"pp","%.3f","Endpoint SoC MAE on clean windows at the fitting duration");
        end
    end

    % Clean and all-complete test windows answer different questions. Keep
    % both counts and both errors even when a long duration has no coverage.
    begin = first; finish = last;
    add("ReplayDurations",numel(cfg.windowHours),"durations","%d","Number of configured replay durations");
    begin = boundaries(3); finish = boundaries(4);
    for k=1:numel(cfg.windowHours)
        hours = cfg.windowHours(k);
        prefix = "Replay"+string(k);
        add(prefix+"Hours",hours,"h","%g","Target length of each complete test window");
        rows = performance(performance.Model==model.Type & performance.Hours==hours ...
            & performance.Split=="Test",:);
        for subset=["Clean","All complete"]
            row = rows(rows.Subset==subset,:);
            tag = prefix+erase(subset," complete");
            add(tag+"Windows",row.Windows,"windows","%d","Test windows in the specified subset");
            add(tag+"MAEPp",row.MAE_pp,"pp","%.3f","Fitted model endpoint SoC MAE");
            add(tag+"BiasPp",row.Bias_pp,"pp","%.3f","Fitted endpoint SoC minus observed endpoint SoC");
            add(tag+"MAEKWh",row.EndpointMAE_kWh,"kWh","%.3f","Endpoint MAE on the assumed internal energy scale");
        end
    end
    assert(numel(unique(T.Key))==height(T),'Duplicate Battery thesis result key.');
    T.PeriodStartUTC = periodStart;
    T.PeriodEndUTCExclusive = periodEnd;
    T.GeneratedUTC = repmat(utcStamp(datetime('now','TimeZone','UTC')),height(T),1);

    function addDate(key,date)
        fmt = "d MMMM yyyy";
        if date~=dateshift(date,'start','day'), fmt = fmt+" HH:mm:ss.SSS"; end
        add(key,posixtime(date),"epoch seconds","%.3f",string(date,fmt,"en_US"));
    end

    function add(key,value,unit,fmt,context)
        assert(isnumeric(value) && isscalar(value),'Expected one numeric value for %s.',key);
        display = "NA";
        if isfinite(value), display = string(sprintf(fmt,value)); end
        T(end+1,:) = {key,value,unit,display,context};
        periodStart(end+1,1) = utcStamp(begin);
        periodEnd(end+1,1) = utcStamp(finish);
    end
end
function value = utcStamp(t)
    t.TimeZone = 'UTC';
    t.Format = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
    value = string(t);
end
function publishThesisResults(metrics,folder,fileName)
    % Stage in the destination directory: a failed write cannot leave a
    % partially written CSV at the path read by LaTeX.
    if ~isfolder(folder), mkdir(folder); end
    destination = fullfile(folder,fileName);
    temporary = [tempname(folder) '.csv'];
    cleanup = onCleanup(@() removeTemporaryFile(temporary)); %#ok<NASGU>
    writetable(metrics,temporary,'Encoding','UTF-8','QuoteStrings',false);
    [ok,message] = movefile(temporary,destination,'f');
    assert(ok,'Could not publish thesis results to %s: %s',destination,message);
    fprintf('Chapter 4 thesis results (%d keys): %s\n',height(metrics),destination);
end

function removeTemporaryFile(path)
    if isfile(path), delete(path); end
end
