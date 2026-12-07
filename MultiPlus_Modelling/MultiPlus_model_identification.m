%% MultiPlus inverter/charger model identification
% Purpose      Fit linear and quadratic effective loss curves for charging and
%              inverter operation. Validate the choice in each direction and
%              test the signed conversion used in household demand reconstruction.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Run this script beside MultiPlus_model.m after V6 VRM preprocessing
%              and charge-controller identification. Section 1 controls the
%              inputs, chronological split, plot selection and thesis export.
%              Run Section 9 alone to redraw the two-panel thesis figure from
%              this stage's saved identification results, including in a fresh session.
%              Set cfg.compareEfficiencyOnly to true for a validation-only
%              comparison of inverter fits with and without the datasheet limit.
%              Set cfg.huberMode to "compare" for a paired validation check.
%              Use "on" or "off" to fit and export the chosen weighting.
% Input        The V6 VRM_API_preprocessed.mat supplies API15 and native measurements.
%              The charge-controller parameter MAT must originate from that VRM run.
% Output       multiplus_results/MultiPlus_model_parameters.mat supplies
%              SelectedModel to simulation and reconstruction. Detailed tables
%              and audit inputs are in MultiPlus_identification_results.mat.
%              MultiPlus_initial_loss_curves.png shows the full fitted range
%              in each direction. MultiPlus_CandidateReport.csv compares the
%              validation and test errors of the four fitted curves.
%              MultiPlus_Output_Index.csv lists the regular outputs.
%              thesis_results/MultiPlus_model_identification.csv supplies the
%              Chapter 4 values (LaTeX dataset name MultiPlus).
% Conventions  AC is positive for absorption and DC for delivery to the bus.
%              Effective loss = AC minus DC. Power in W, energy in kWh.
%              Native observations are UTC points, API15 uses UTC interval starts.
% Quality      Fit the effective bus balance (battery minus controller output).
%              Compare VE.Bus DC on matched rows. The reviewed test period
%              informed development and is reported as a later evaluation.
% API manual   https://vrm-api-docs.victronenergy.com/
% Datasheet    Victron MultiPlus-II 230 V technical specifications (48/5000).
%              https://www.victronenergy.com/upload/documents/Datasheet-MultiPlus-II-inverter-charger-EN.pdf
% AI support   AI tools assisted with documentation, input handling, audit
%              consistency and export of locally calculated thesis results.
clearvars; clc; close all;

%% 1. Configure identification and select the stage inputs
cfg.selectFilesAgain = false; % Set true to choose the API15 MAT in MATLAB Desktop.
cfg.validationStart = datetime(2026,9,29,'TimeZone','UTC');
cfg.testStart = datetime(2026,10,27,'TimeZone','UTC');
cfg.stableStep_W = 50;
cfg.validStep_s = [50 70];
cfg.maxFitPower_W = 12000;
cfg.idleBand_W = 25;
cfg.lowPowerBoundary_W = 500;
cfg.standbyMax_W = 250;
cfg.simpleTolerance = 0.02;
cfg.chargeControllerInactive_W = 10; % both PV input and DC output magnitude; not a solar-elevation test
% Effective loss boundary: MultiPlus + external DC auxiliary loads/wiring.
% Battery internal standby belongs in the battery model, subject to sensor boundary.
% Cerbo 3 W is an assumption, not measured at 48 V. Do NOT subtract it again.
cfg.multiNominalIdle_W = 3*18;
cfg.cerboAssumed_W = 3;
cfg.standbyFixed_W = cfg.multiNominalIdle_W+cfg.cerboAssumed_W;
cfg.batteryInternalStandby_W = NaN; % unresolved; never silently set to zero
cfg.maxInverterEfficiency = 1; % Physical bounds only; use 0.96 to impose the datasheet ceiling.
cfg.compareEfficiencyOnly = false; % Compare both settings on the same validation data and return before export.
cfg.envelopeTolerance_W = 1e-5; % continuous constraint numerical tolerance
cfg.maxPhaseCancellation_W = 50;
cfg.powerEdges_W = [0 25 50 100 250 500 1000 2000 3000 5000 8000 12000 Inf];
cfg.minBinTrain = 20;
cfg.minBinValidation = 10;
cfg.huberMode = "off"; % "compare": validation report only; "on" or "off": normal identification and export.
mustBeMember(cfg.huberMode,["compare","on","off"]);
cfg.huberDelta_W = 30;
cfg.irlsIterations = 8;
cfg.makePlots = true;          % One full-range comparison with a panel per direction.
cfg.makeDiagnosticPlots = false; % Additional current balance, power-bin and reconstruction figures.
cfg.savePlots = true;
cfg.plotBinWidth_W = 100;      % Plot medians only in bins with at least five readings.
cfg.plotTailPct = 0.5;         % Vertical display limits only. Zero shows every reading.
validateattributes(cfg.plotBinWidth_W,{'numeric'},{'scalar','finite','positive'});
validateattributes(cfg.plotTailPct,{'numeric'},{'scalar','finite','>=',0,'<',50});
cfg.writeCSV = true;           % Diagnostic tables in multiplus_results.
cfg.writeThesisResults = true; % Independent of diagnostics and plotting.
cfg.thesisResultsFolder = 'thesis_results';

root=fileparts(mfilename('fullpath'));
assert(~isempty(root),'Save this script in MultiPlus_Modelling before running it.');
projectFolder=fileparts(root);
inputFolder=fullfile(projectFolder,'VRM_Preprocessing','api_results');
source=fullfile(inputFolder,'VRM_API_preprocessed.mat');
if cfg.selectFilesAgain
    assert(usejava('desktop'),'Manual file selection requires MATLAB Desktop.');
    initial=inputFolder; if ~isfolder(initial),initial=projectFolder;end
    [f,d]=uigetfile({'*.mat','MAT files'},'Select preprocessed VRM data',fullfile(initial,'VRM_API_preprocessed.mat'));
    if isequal(f,0), fprintf('MultiPlus identification cancelled.\n'); return; end
    source=fullfile(d,f);
end
assert(isfile(source),'Missing upstream stage output: %s. Run VRM_API_preprocessing.m first.',source);
assert(isfile(fullfile(root,'MultiPlus_model.m')),'Place MultiPlus_model.m beside the identification script.');
chargeControllerDir=fullfile(projectFolder,'ChargeController_Modelling');
chargeControllerFile=fullfile(chargeControllerDir,'charge_controller_results','ChargeController_model_parameters.mat');
assert(isfile(chargeControllerFile)&&isfile(fullfile(chargeControllerDir,'ChargeController_model.m')),'Run ChargeController_model_identification.m first. Missing model or parameters: %s',chargeControllerFile);
addpath(root); addpath(chargeControllerDir);
B=load(chargeControllerFile,'SelectedModel','Metadata');
assert(isfield(B,'SelectedModel'),'SelectedModel missing from charge controller parameters.');
out=fullfile(root,'multiplus_results'); if ~isfolder(out),mkdir(out);end
assert(ismember('API15',who('-file',source)), 'The selected MAT must contain API15.');
S = load(source,'API15','Metadata');
assert(isfield(S,'Metadata') && isfield(S.Metadata,'VRMRunID'), ...
    ['Selected VRM MAT lacks Metadata.VRMRunID: %s\n' ...
     'Check the selected path. To rebuild from the existing V6 acquisition, run %s.'], ...
    source,fullfile(projectFolder,'VRM_Preprocessing','VRM_API_preprocessing.m'));
vrmRunID = S.Metadata.VRMRunID;
fprintf('VRM stage input: %s\nVRM run ID: %s\n',source,vrmRunID);
assert(isfield(B,'Metadata') && isfield(B.Metadata,'VRMRunID'), ...
    ['Charge-controller parameters lack Metadata.VRMRunID: %s\n' ...
     'Run %s using the VRM MAT shown above.'], ...
    chargeControllerFile,fullfile(chargeControllerDir,'ChargeController_model_identification.m'));
assert(strcmp(B.Metadata.VRMRunID,vrmRunID), ...
    ['VRM run ID %s differs from charge-controller run ID %s in %s.\n' ...
     'Run %s using the VRM MAT shown above.'], ...
    vrmRunID,B.Metadata.VRMRunID,chargeControllerFile,fullfile(chargeControllerDir,'ChargeController_model_identification.m'));
A = S.API15;
clear S
assert(istable(A) && ~isempty(A) && ismember('Time',A.Properties.VariableNames) ...
    && isdatetime(A.Time) && ~isempty(A.Time.TimeZone) && ~any(isnat(A.Time)) ...
    && all(diff(A.Time)>seconds(0)), 'Expected increasing zoned quarter-hour timestamps in API15.');
A.Time.TimeZone = 'UTC';

%% 2. Read native measurements and assign chronological periods
nativeSource = string(source);
M = readNativeMeasurements(source);
t = M.Time;
fprintf('VRM quarter-hours: %s\nNative MultiPlus measurements: %s\n',source,nativeSource);
x=M.multi_ac_W(:); yVI=M.multi_dc_W(:); yBus=M.bat_dc_W(:)-M.mppt_dc_W(:); n=numel(x);dt=seconds(diff(t));
assert(all(dt>0)&&cfg.validationStart<cfg.testStart,'Invalid timestamps or split.');
split=splitAt(t,cfg); names=["Train","Validation","Test"]; refs=["VEbus","DCBus"]; % Test label retained for compatibility; previously reviewed.
Y=[yVI,yBus]; valid=all(isfinite([x,Y]),2);
goodStep=dt>=cfg.validStep_s(1)&dt<=cfg.validStep_s(2); same=diff(split)==0;
[baseMask,busStable,lowCancel,phaseAC,phaseGross,phaseCancel] = busFitMask(M,cfg,goodStep & same);
if cfg.compareEfficiencyOnly || cfg.huberMode=="compare"
    beforeTest = split==1 | split==2;
    if cfg.compareEfficiencyOnly
        % The original efficiency comparison used Huber unless explicitly disabled.
        EfficiencyComparison = compareEfficiencyLimits(x(beforeTest),yBus(beforeTest), ...
            baseMask(beforeTest),split(beforeTest),cfg);
        disp(EfficiencyComparison);
    else
        validationAPI = A(A.Time>=cfg.validationStart & A.Time<cfg.testStart,:);
        [HuberFitComparison,HuberReconstructionComparison] = compareHuberFits( ...
            x(beforeTest),yBus(beforeTest),baseMask(beforeTest),split(beforeTest), ...
            validationAPI,B.SelectedModel,cfg);
        fprintf('Huber comparison on validation data. No model or thesis outputs written.\n');
        fprintf('MAE differences in watts (bin weights only minus bin weights with Huber).\n');
        disp(HuberFitComparison);
        disp(HuberReconstructionComparison);
    end
    return
end
for period=1:3
    assert(any(valid & split==period),'V6 native AC/DC data have no matched observations in the %s period.',char(names(period)));
end
% Fair paired comparison: both references must meet the SAME stability mask.
st=goodStep&same&valid(1:end-1)&valid(2:end)&abs(diff(x))<=cfg.stableStep_W&all(abs(diff(Y))<=cfg.stableStep_W,2);
stable=[false;st]&[st;false];
reg=regime(x,cfg); regNames=["Near zero AC","AC input low","AC input high","AC output low","AC output high"];
% Joint stability retained solely for matched-reference diagnostics.
RegimeSupport=table();
for j=1:5
    tr=valid&split==1&reg==j; va=valid&split==2&reg==j;
    RegimeSupport=[RegimeSupport;table(regNames(j),nnz(tr),nnz(va),nnz(tr&stable),nnz(va&stable), ...
        'VariableNames',{'Regime','TrainRows','ValidationRows','JointStableTrain','JointStableValidation'})];
end
fprintf('Test period has been reviewed in previous revisions; not an untouched holdout.\n');disp(RegimeSupport);
%% 3. Current and power balance audit
% rP = measured VE.Bus DC - DC-bus-implied DC. Negative rP is not a passive loss.
rP=yVI-yBus; rI=M.multi_A+M.mppt_A-M.bat_A;
% Exact algebraic decomposition using battery terminal voltage as reference:
% rP = Vbat*rI + (Vmulti-Vbat)*Imulti + (Vcc-Vbat)*Icc
%      + (reported charge controller DC power - Vcc*Icc).
rCurrent=M.bat_V.*rI;
rVoltage=(M.multi_V-M.bat_V).*M.multi_A+(M.mppt_V-M.bat_V).*M.mppt_A;
rChargeController=M.mppt_dc_W-M.mppt_V.*M.mppt_A;
qCheck=all(isfinite([rP,rCurrent,rVoltage,rChargeController]),2);
assert(~any(qCheck)||max(abs(rP(qCheck)-rCurrent(qCheck)-rVoltage(qCheck)-rChargeController(qCheck)))<1e-5,'Current/power decomposition inconsistent.');
pvKnown=isfinite(M.mppt_input_W)&isfinite(M.mppt_dc_W);
pvOff=pvKnown&abs(M.mppt_input_W)<=cfg.chargeControllerInactive_W&abs(M.mppt_dc_W)<=cfg.chargeControllerInactive_W;
pvOn=pvKnown&~pvOff;
BalanceAudit=table(); LossAudit=table();
for s=1:3
    for k=1:5
        for v=1:3
            if v==1,pv=true(n,1);label="All PV";elseif v==2,pv=pvOff;label="Charge controller inactive";else,pv=pvOn;label="Charge controller active";end
            q=valid&split==s&reg==k&stable&pv;
            z=q&qCheck;
            BalanceAudit=[BalanceAudit;table(names(s),regNames(k),label,nnz(z),mean(rP(z)),mean(abs(rP(z))),mean(rI(z)),mean(abs(rI(z))),mean(rCurrent(z)),mean(rVoltage(z)),mean(rChargeController(z)), ...
                'VariableNames',{'Split','Regime','PVMode','Samples','PowerBias_W','PowerMAE_W','CurrentBias_A','CurrentMAE_A','CurrentTerm_W','VoltageTerm_W','ChargeControllerTerm_W'})];
        end
    end
    for v=1:3
        if v==1,pv=true(n,1);label="All PV";elseif v==2,pv=pvOff;label="Charge controller inactive";else,pv=pvOn;label="Charge controller active";end
        q=valid&split==s&pv;
        seg=goodStep&q(1:end-1)&q(2:end);
        [eVI,eBus,h]=pairedIntegral(x-yVI,x-yBus,dt,seg);
        LossAudit=[LossAudit;table(names(s),label,nnz(q),nnz(q&stable),nnz(q&x-yVI<0),nnz(q&x-yBus<0),h,eVI,eBus,eBus-eVI, ...
            'VariableNames',{'Split','PVMode','Rows','StableRows','NegativeVEBusLoss','NegativeBusLoss','Hours','VEBusLoss_kWh','BusLoss_kWh','Difference_kWh'})];
    end
end
disp(LossAudit);disp(BalanceAudit(BalanceAudit.PVMode=="Charge controller inactive",:));
%% 4. Empirical power-bin, idle and phase-cancellation investigation
% Direct AC phase differences, not AC loads. Sign convention as above.
phaseSpread=max(abs(phaseAC),[],2)-min(abs(phaseAC),[],2);
assert(max(abs(sum(phaseAC(valid,:),2)-x(valid)),[],'omitnan')<1e-5,'AC phase sum mismatch.');
LossBus=x-yBus; LossVI=x-yVI;
PowerBins=table(); PhaseAudit=table(); IdleAudit=table();
for ss=1:3
    for vv=1:3
        if vv==1,pv=true(n,1);label="All PV";elseif vv==2,pv=pvOff;label="Charge controller inactive";else,pv=pvOn;label="Charge controller active";end
        for side=[1 -1]
            for k=1:numel(cfg.powerEdges_W)-1
                lo=cfg.powerEdges_W(k);hi=cfg.powerEdges_W(k+1);
                q=valid&split==ss&pv&side*x>=lo&side*x<hi;
                if side<0,q=q&x<0;end
                for mode=1:3
                    if mode==1,m=q;lab="All";elseif mode==2,m=q&busStable;lab="Stable";else,m=q&busStable&lowCancel;lab="Stable low cancellation";end
                    PowerBins=[PowerBins;binRow(names(ss),label,side,lo,hi,lab,x,yBus,LossVI,LossBus,phaseCancel,phaseSpread,m)];
                end
            end
        end
        % Idle is selected on measured bus quantities, not on model predictions.
        for k=1:2
            if k==1,q=valid&split==ss&pv&busStable&lowCancel&abs(yBus)<=10&abs(x)<=250;lab="Bus DC near zero";
            else,q=valid&split==ss&pv&busStable&lowCancel&abs(x)<=25;lab="AC near zero";end
            IdleAudit=[IdleAudit;table(names(ss),label,lab,nnz(q),median(x(q)),median(yBus(q)),median(LossBus(q)),median(LossVI(q)), ...
                'VariableNames',{'Split','PVMode','Regime','Samples','MedianAC_W','MedianBusDC_W','MedianBusLoss_W','MedianVEBusLoss_W'})];
        end
    end
    for k=1:4
        e=[0 10 50 250 Inf];q=valid&split==ss&busStable&phaseCancel>=e(k)&phaseCancel<e(k+1);
        PhaseAudit=[PhaseAudit;table(names(ss),e(k),e(k+1),nnz(q),median(abs(x(q))),median(phaseGross(q)),median(phaseSpread(q)),median(LossBus(q)),mean(LossBus(q)), ...
            'VariableNames',{'Split','CancellationLower_W','CancellationUpper_W','Samples','MedianNetMagnitude_W','MedianGross_W','MedianPhaseSpread_W','MedianBusLoss_W','MeanBusLoss_W'})];
    end
end
%% 5. Fit the charge and discharge branches and evaluate the native model
% Effective idle is fixed. A configured efficiency below one adds a loss floor.
% Discharge envelope: L(Q)>=max(L0,(1/etaMax-1)*Q).
% Fit stable, low phase cancellation training rows only. The reviewed test
% period has informed the methodology, so it is not an untouched holdout.
% Equal initial weight per sufficiently populated signed power bin; optional Huber reweighting.
% Persist empirical results even if stricter fit support proves insufficient.
if cfg.writeCSV
    writetable(PowerBins,fullfile(out,'MultiPlus_PowerBins.csv'));
    writetable(PhaseAudit,fullfile(out,'MultiPlus_PhaseAudit.csv'));
    writetable(IdleAudit,fullfile(out,'MultiPlus_IdleAudit.csv'));
end
[BusModel,CandidateReport,FitBinSupport,FitIllustration]=fitBusCurves(x,yBus,baseMask,split,cfg);
% Continuous envelope is checked analytically during fitting; dense grid is an additional audit.
probeQ=linspace(0,2*BusModel.PfitMaxDischarge_W,4001)';[~,probeL]=MultiPlus_model(-probeQ,BusModel);
assert(all(probeL+2*cfg.envelopeTolerance_W >= max(cfg.standbyFixed_W,(1/cfg.maxInverterEfficiency-1)*probeQ)),'Discharge efficiency envelope violated.');
probeQ=linspace(0,2*BusModel.PfitMaxCharge_W,4001)';[~,probeL]=MultiPlus_model(probeQ,BusModel);
assert(all(probeL+1e-8>=cfg.standbyFixed_W),'Charging loss drops below fixed effective idle floor.');
Models={BusModel}; modelNames="DCBus";
pc=BusModel.PfitMaxCharge_W;pd=BusModel.PfitMaxDischarge_W;
fprintf('Selected loss curves: charging %s, inverter %s. Effective standby %.2f W; mean of directional validation scores %.3f W.\n', ...
    displayFamily(BusModel.ChargeType),displayFamily(BusModel.DischargeType),cfg.standbyFixed_W,BusModel.ValidationScore_W);
disp(FitBinSupport);disp(IdleAudit(IdleAudit.PVMode=="Charge controller inactive",:));disp(PhaseAudit);
disp(PowerBins(PowerBins.PVMode=="Charge controller inactive"&PowerBins.Subset=="Stable low cancellation"&PowerBins.Side==-1&PowerBins.Samples>0,:));
disp(CandidateReport(:,{'Side','Curve','Selected','BalancedValidationMAE_W', ...
    'NativeValidationPairs','NativeValidationMAE_W','NativeTestPairs','NativeTestMAE_W','NativeTestBias_W'}));
fprintf('Selected coefficients (standby, charging, inverter operation):\n');
disp(BusModel.Coefficients);
ExtrapolationAudit=table();
for ss=1:3
    q=valid&split==ss;
    ExtrapolationAudit=[ExtrapolationAudit;table(names(ss),nnz(q),nnz(q&x>pc),nnz(q&x< -pd),pc,pd, ...
        'VariableNames',{'Split','Samples','AboveChargeFit','AboveDischargeFit','ChargeFitMax_W','DischargeFitMax_W'})];
end
ExtrapolationAudit.AboveChargeValidation=nan(height(ExtrapolationAudit),1);
ExtrapolationAudit.AboveDischargeValidation=nan(height(ExtrapolationAudit),1);
for ss=1:3
    q=valid&split==ss;
    ExtrapolationAudit.AboveChargeValidation(ss)=nnz(q&x>BusModel.PvalMaxCharge_W);
    ExtrapolationAudit.AboveDischargeValidation(ss)=nnz(q&x< -BusModel.PvalMaxDischarge_W);
end
fprintf('Training fit limits: +%.0f / -%.0f W; selection-supported validation maxima: +%.0f / -%.0f W\n',pc,pd,BusModel.PvalMaxCharge_W,BusModel.PvalMaxDischarge_W);
disp(ExtrapolationAudit);
mCount=numel(Models); P=nan(n,mCount); NativePerformance=table(); NativeEnergy=table(); NativeInverse=table(); InverseCheck=table();
for j=1:mCount
    c=Models{j};[P(:,j),L]=MultiPlus_model(x,c);
    probe=linspace(-2*c.PfitMaxDischarge_W,2*c.PfitMaxCharge_W,4001)';[z,l]=MultiPlus_model(probe,c);back=MultiPlus_model(z,c,"dc_to_ac");
    assert(all(l>=-1e-8)&&all(diff(z)>0)&&max(abs(back-probe))<1e-5,'Physical/inverse self-check failed.');
    InverseCheck=[InverseCheck;table(modelNames(j),min(l),min(diff(z)./diff(probe)),max(abs(back-probe)), ...
        'VariableNames',{'Model','MinLoss_W','MinTransferSlope','RoundtripMax_W'})];
    acFromBus=MultiPlus_model(yBus,c,"dc_to_ac");
    if j==1, selectedNativeInverse = acFromBus; end % BusModel is Models{1}.
    for s=1:3
        q=valid&split==s;
        NativeInverse=[NativeInverse;metric(modelNames(j),names(s),"All",x,acFromBus,q); ...
            metric(modelNames(j),names(s),"Joint stable",x,acFromBus,q&stable); ...
            metric(modelNames(j),names(s),"Charge controller inactive",x,acFromBus,q&pvOff); ...
            metric(modelNames(j),names(s),"Charge controller active",x,acFromBus,q&pvOn)];
    end
    % Evaluate BOTH target references for every fitted model, on matched rows.
    for r=1:2
        for s=1:3
            q=valid&split==s;
            for k=1:5
                switch k
                    case 1,z=q;label="All";
                    case 2,z=q&stable;label="Joint stable";
                    case 3,z=q&~stable;label="Dynamic";
                    case 4,z=q&pvOff;label="Charge controller inactive";
                    case 5,z=q&pvOn;label="Charge controller active";
                end
                R=metric(modelNames(j),names(s),label,Y(:,r),P(:,j),z);
                NativePerformance=[NativePerformance;addvars(R,refs(r),'After','Model','NewVariableNames','Target')];
            end
            seg=goodStep&q(1:end-1)&q(2:end);
            [et,ep,h]=pairedIntegral(x-Y(:,r),L,dt,seg);
            NativeEnergy=[NativeEnergy;table(modelNames(j),refs(r),names(s),h,et,ep,ep-et,100*(ep-et)/et, ...
                'VariableNames',{'Model','Target','Split','Hours','ReferenceLoss_kWh','PredictedLoss_kWh','Error_kWh','Error_pct'})];
        end
    end
end
disp(InverseCheck);disp(NativePerformance(NativePerformance.Split=="Test",:));disp(NativeEnergy);disp(NativeInverse(NativeInverse.Split=="Test",:));
%% 6. 15-minute native aggregation and inverse reconstruction
% Full coverage only, trapezoids over valid adjacent point samples.
% Include the native inverse of the selected model for the optional audit.
% Keep the established Q.Power_W column layout for existing callers.
Q=aggregateComparison(t,[x,yVI,yBus,abs(x),P,selectedNativeInverse],valid,goodStep);
Q.NativeInverseAC_W=Q.Power_W(:,end);
Q.Power_W=Q.Power_W(:,1:end-1);
Q.AC_W=Q.Power_W(:,1);Q.VEBusDC_W=Q.Power_W(:,2);Q.BusDC_W=Q.Power_W(:,3);
Q.Cancellation_W=max(0,Q.Power_W(:,4)-abs(Q.AC_W)); qs=splitAt(Q.Time,cfg);
QuarterPerformance=table();QuarterEnergy=table();
for j=1:mCount
    c=Models{j};pMean=MultiPlus_model(Q.AC_W,c);pIntegrated=Q.Power_W(:,4+j);
    acBus=MultiPlus_model(Q.BusDC_W,c,"dc_to_ac"); acVI=MultiPlus_model(Q.VEBusDC_W,c,"dc_to_ac");
    for s=1:3
        for k=1:7
            q=Q.Complete&qs==s;
            switch k
                case 1,ref=Q.BusDC_W;pred=pIntegrated;label="Integrated prediction vs bus DC";
                case 2,ref=Q.BusDC_W;pred=pMean;label="Mean AC prediction vs bus DC";
                case 3,ref=pIntegrated;pred=pMean;label="Aggregation only";
                case 4,ref=Q.AC_W;pred=acBus;label="Inverse from bus DC";
                case 5,ref=Q.AC_W;pred=acVI;label="Inverse from VEbus DC";
                case 6,ref=Q.AC_W;pred=acBus;label="Inverse bus DC, cancellation >50 W";q=q&Q.Cancellation_W>50;
                case 7,ref=pIntegrated;pred=pMean;label="Aggregation only, cancellation >50 W";q=q&Q.Cancellation_W>50;
            end
            QuarterPerformance=[QuarterPerformance;metric(modelNames(j),names(s),label,ref,pred,q)];
            R=energyRow(names(s),label,ref,pred,q);
            QuarterEnergy=[QuarterEnergy;addvars(R,modelNames(j),'Before',1,'NewVariableNames','Model')];
        end
    end
end
disp(QuarterPerformance(QuarterPerformance.Split=="Test",:));
%% 7. Historical counter route: common API15 support
reqA={'Time','multi_ac_W','multi_V','multi_A','bat_dc_W','mppt_dc_W','bat_net_kWh','mppt_yield_kWh','AnyProvisionalZero','BothDirections'};
assert(all(ismember(reqA,A.Properties.VariableNames)),'Required API15 fields missing.');
at=A.Time;at.TimeZone='UTC';as=splitAt(at,cfg);refAC=A.multi_ac_W;
[dcHist,apiCommon,dcVI,dcBus,counterPV_W] = historicalPowerInputs(A,B.SelectedModel);
APIComparison=table();APIEnergy=table();CounterQuality=table();apiPred=nan(height(A),mCount);apiBus=apiPred;
for j=1:mCount
    c=Models{j}; apiPred(:,j)=MultiPlus_model(dcHist,c,"dc_to_ac");apiBus(:,j)=MultiPlus_model(dcBus,c,"dc_to_ac");
    pVI=MultiPlus_model(dcVI,c,"dc_to_ac");
    for s=1:3
        q=apiCommon&as==s;
        for k=1:3
            switch k
                case 1,pred=pVI;label="Inverse VEbus DC";
                case 2,pred=apiBus(:,j);label="Inverse measured bus DC";
                case 3,pred=apiPred(:,j);label="Inverse counter bus DC";
            end
            APIComparison=[APIComparison;metric(modelNames(j),names(s),label,refAC,pred,q)];
            R=energyRow(names(s),label,refAC,pred,q);APIEnergy=[APIEnergy;addvars(R,modelNames(j),'Before',1,'NewVariableNames','Model')];
        end
        for k=1:3
            switch k
                case 1,z=q&A.AnyProvisionalZero;label="Any provisional zero";
                case 2,z=q&~A.AnyProvisionalZero;label="No provisional zero";
                case 3,z=q&A.BothDirections;label="Both battery directions";
            end
            CounterQuality=[CounterQuality;metric(modelNames(j),names(s),label,refAC,apiPred(:,j),z)];
        end
    end
end
disp(APIComparison);disp(APIEnergy);disp(CounterQuality(CounterQuality.Split=="Test",:));
%% 8. Export model parameters, diagnostics and Chapter 4 results
% SelectedModel is the fitted effective DC-bus model for downstream stages.
BusModel.IncludesExternalDCAuxiliary=true;
BusModel.BatteryInternalStandby_W=NaN;
BusModel.StandbyEffective_W=cfg.standbyFixed_W;
SelectedModel=BusModel;Models{1}=BusModel;
% Source paths in metadata are provenance only; downstream stages resolve files relative to their scripts.
Metadata=struct('Source',source,'NativeSource',nativeSource,'VRMRunID',vrmRunID,'ChargeControllerSource',chargeControllerFile,'FitTarget','DCBus: reported battery terminal power minus reported charge controller DC power; VEbus measurement retained as reference', ...
    'SignConvention','Positive AC absorption; positive DC delivery; loss=AC-DC', ...
    'Scope','Effective MultiPlus + external DC-bus auxiliary/wiring losses; Battery internal standby not identified; no off mode or capacity limits', ...
    'Selection','Bus-stable low phase cancellation; equal training-supported bins; constrained least squares; fixed standby and total-loss discharge envelope; validation-only candidate ranking', ...
    'HuberWeighting',cfg.huberMode=="on", ...
    'Integration','Trapezoidal point-sample approximation; no gap bridging','ChargeControllerInactiveThreshold_W',cfg.chargeControllerInactive_W, ...
    'Promotion','Fitted parameters require local run and review before downstream use', ...
    'ValidationStatus','Reviewed test period informed methodology; fresh independent validation recommended', ...
    'EfficiencyConstraint',sprintf('Maximum effective inverter efficiency %.4g; L(Q)>=max(L0,(1/etaMax-1)*Q), including extrapolation. At etaMax=1 only the standby and nonnegative loss bounds apply.',cfg.maxInverterEfficiency), ...
    'StandbyAccounting',sprintf('Fixed effective standby = %g W nominal MultiPlus + %g W assumed Cerbo. Already included in the bus model. Battery internal standby is unresolved.',cfg.multiNominalIdle_W,cfg.cerboAssumed_W));
% Freeze the inputs to the optional mixed-quarter comparison with this fit.
% The main model and its downstream parameter file do not depend on the audit.
mixed = apiCommon & as==3 & A.BothDirections;
fields = intersect({'Time','bat_charge_kWh','bat_discharge_kWh','AnyProvisionalZero'}, ...
    A.Properties.VariableNames,'stable');
MixedIntervalInputs = A(mixed,fields);
MixedIntervalInputs.ReferenceAC_W = refAC(mixed);
MixedIntervalInputs.APIBusAC_W = apiBus(mixed,1);
MixedIntervalInputs.CounterAC_W = apiPred(mixed,1);
MixedIntervalInputs.BatteryCounterMinusMeasured_W = 4000*A.bat_net_kWh(mixed)-A.bat_dc_W(mixed);
MixedIntervalInputs.ChargeControllerCounterMinusMeasured_W = ...
    counterPV_W(mixed)-A.mppt_dc_W(mixed);
MixedIntervalInputs.CounterMinusMeasuredDC_W = dcHist(mixed)-dcBus(mixed);
[matched,idx] = ismember(MixedIntervalInputs.Time,Q.Time);
paired = matched;
paired(matched) = Q.Complete(idx(matched));
MixedIntervalInputs.FullNativeCoverage = paired;
MixedIntervalInputs.NativeReferenceAC_W = nan(height(MixedIntervalInputs),1);
MixedIntervalInputs.MinuteInverseAC_W = nan(height(MixedIntervalInputs),1);
MixedIntervalInputs.NativeMeanInverseAC_W = nan(height(MixedIntervalInputs),1);
MixedIntervalInputs.NativeReferenceAC_W(paired) = Q.AC_W(idx(paired));
MixedIntervalInputs.MinuteInverseAC_W(paired) = Q.NativeInverseAC_W(idx(paired));
if any(paired)
    MixedIntervalInputs.NativeMeanInverseAC_W(paired) = MultiPlus_model(Q.BusDC_W(idx(paired)),BusModel,"dc_to_ac");
end

ThesisMetrics = thesisMetrics(t,at,cfg,BusModel,CandidateReport,FitBinSupport, ...
    NativePerformance,QuarterPerformance,APIComparison,CounterQuality);
essential = ["TestNativeDCMAEW","TestQuarterInverseACMAEW","TestCounterACMAEW"];
[have,rowIndex] = ismember(essential,ThesisMetrics.Key);
assert(all(have) && all(isfinite(ThesisMetrics.Value(rowIndex))), ...
    'Insufficient matched test data for native, quarter-hour or historical-counter evaluation. Inspect coverage before publishing.');
reportNames = ["PowerBins","PhaseAudit","IdleAudit","FitBinSupport","ExtrapolationAudit","RegimeSupport","BalanceAudit","LossAudit","CandidateReport","InverseCheck","NativePerformance","NativeEnergy","NativeInverse","QuarterPerformance","QuarterEnergy","APIComparison","APIEnergy","CounterQuality"];
plotNames = "initial_loss_curves";
if cfg.makeDiagnosticPlots
    plotNames = [plotNames,"current_balance","empirical_power_bins","historical_comparison"];
end
files = ["MultiPlus_model_parameters.mat"; "MultiPlus_identification_results.mat"];
descriptions = ["SelectedModel for downstream simulation"; "Full fit and evaluation tables with optional mixed-quarter audit inputs"];
if cfg.writeCSV
    files = [files; "MultiPlus_"+reportNames(:)+".csv"];
    descriptions = [descriptions; reportNames(:)];
end
if cfg.makePlots && cfg.savePlots
    files = [files; "MultiPlus_"+plotNames(:)+".fig"; "MultiPlus_"+plotNames(:)+".png"];
    descriptions = [descriptions; plotNames(:); plotNames(:)];
end
if cfg.writeThesisResults
    files(end+1,1) = fullfile(string(cfg.thesisResultsFolder),'MultiPlus_model_identification.csv');
    descriptions(end+1,1) = "Chapter 4 values (path relative to project root)";
end
OutputIndex = table(files,descriptions,'VariableNames',{'File','Description'});
save(fullfile(out,'MultiPlus_model_parameters.mat'),'SelectedModel','BusModel','Metadata','cfg','-v7');
save(fullfile(out,'MultiPlus_identification_results.mat'),'SelectedModel','BusModel','Models','modelNames','CandidateReport','FitBinSupport','FitIllustration','ExtrapolationAudit','PowerBins','PhaseAudit','IdleAudit','RegimeSupport','BalanceAudit','LossAudit','InverseCheck','NativePerformance','NativeEnergy','NativeInverse','Q','QuarterPerformance','QuarterEnergy','APIComparison','APIEnergy','CounterQuality','MixedIntervalInputs','ThesisMetrics','OutputIndex','Metadata','cfg','-v7.3');
if cfg.writeCSV
    % The first three reports were written before fitting.
    for name=reportNames(4:end)
        R=eval(char(name));writetable(R,fullfile(out,"MultiPlus_"+name+".csv"));
    end
end
if cfg.writeThesisResults
    publishThesisResults(ThesisMetrics,fullfile(projectFolder,cfg.thesisResultsFolder), ...
        'MultiPlus_model_identification.csv');
end

%% 9. Redraw the candidate figure from saved results
% This section can run independently. If running it outside the script context,
% set the MATLAB Current Folder to MultiPlus_Modelling.
plotScriptFolder = fileparts(mfilename('fullpath'));
if isempty(plotScriptFolder), plotScriptFolder = pwd; end
plotFolder = fullfile(plotScriptFolder,'multiplus_results');
plotFile = fullfile(plotFolder,'MultiPlus_identification_results.mat');
assert(isfile(plotFile),'Expected the saved MultiPlus fit at %s. Check the script location and Current Folder.',plotFile);
plotData = load(plotFile,'FitIllustration','cfg');
if plotData.cfg.makePlots
    plotCandidateFits(plotData.FitIllustration,plotFolder,plotData.cfg);
end
clear plotData

%% 10. Additional diagnostics and output index
if cfg.makePlots && cfg.makeDiagnosticPlots
    f=figure('Name','DC current and power balance');tiledlayout(2,2);
    q=find(valid&stable&split==3);q=q(1:max(1,ceil(numel(q)/12000)):end);
    for v=1:2
        if v==1,z=q(pvOff(q));label='Charge controller inactive';else,z=q(pvOn(q));label='Charge controller active';end
        nexttile;scatter(yVI(z),rP(z),5,'.');grid on;xlabel('VEbus DC [W]');ylabel('DC balance residual [W]');title(label);
        nexttile;scatter(M.multi_A(z),rI(z),5,'.');grid on;xlabel('VEbus current [A]');ylabel('Current balance residual [A]');title(label);
    end;saveFig(f,out,'MultiPlus_current_balance',cfg);
    f=figure('Name','Empirical bus loss by power');tiledlayout(2,2);
    for side=[1 -1]
        for ss=[1 2]
            nexttile;hold on;
            for pv=["Charge controller inactive","Charge controller active"]
                R=PowerBins(PowerBins.Side==side&PowerBins.Split==names(ss)&PowerBins.PVMode==pv&PowerBins.Subset=="Stable low cancellation"&PowerBins.Samples>=cfg.minBinValidation,:);
                errorbar(R.MedianAbsAC_W,R.MedianBusLoss_W,R.MedianBusLoss_W-R.Q25BusLoss_W,R.Q75BusLoss_W-R.MedianBusLoss_W,'o-','DisplayName',pv);
            end
            a=linspace(0,sideMax((3-side)/2,pc,pd),300)';[~,l]=MultiPlus_model(side*a,BusModel);plot(a,l,'k-','DisplayName','Effective total-loss envelope');
            grid on;xlabel('|AC| [W]');ylabel('Bus loss [W]');title(names(ss)+" / "+sideLabel((3-side)/2));legend('Location','best');
        end
    end;saveFig(f,out,'MultiPlus_empirical_power_bins',cfg);
    f=figure('Name','Historical inverse reconstruction');tiledlayout(2,2);
    for s=2:3
        q=apiCommon&as==s;
        nexttile;hold on;for j=1:mCount,plot(at(q),cumsum((apiBus(q,j)-refAC(q))/4000),'DisplayName',modelNames(j));end
        grid on;ylabel('Cumulative AC error [kWh]');title(names(s)+" measured bus");legend('Location','best');
        nexttile;hold on;for j=1:mCount,plot(at(q),cumsum((apiPred(q,j)-refAC(q))/4000),'DisplayName',modelNames(j));end
        grid on;ylabel('Cumulative AC error [kWh]');title(names(s)+" counter bus");legend('Location','best');
    end;saveFig(f,out,'MultiPlus_historical_comparison',cfg);
end
if cfg.writeCSV
    writetable(OutputIndex,fullfile(out,'MultiPlus_Output_Index.csv'));
end
fprintf('\nResults saved in %s\nParameters saved for downstream use after review.\n',out);
%% Local functions
function comparison = compareEfficiencyLimits(x,y,baseMask,split,cfg)
% Score the existing linear and quadratic candidates using identical training
% and validation masks. Peak efficiency is sampled on the fitted AC power range.
comparison = table();
for limit = [0.96 1]
    cfg.maxInverterEfficiency = limit;
    [~,report,~,curves] = fitBusCurves(x,y,baseMask,split,cfg);
    rows = report(report.Side=="AC output",{'Curve','Selected','BalancedValidationMAE_W','NativeValidationMAE_W'});
    q = curves(2).Power_W(2:end);
    losses = [curves(2).LinearLoss_W(2:end),curves(2).QuadraticLoss_W(2:end)];
    assert(isequal(rows.Curve,["linear";"quadratic"]),'Unexpected inverter candidates.');
    rows.PeakFitGridEfficiency_pct = (100*max(q./(q+losses),[],1))';
    setting = "Datasheet limit";
    if limit==1, setting = "Physical bounds only"; end
    rows = addvars(rows,repmat(setting,height(rows),1),'Before','Curve','NewVariableNames','Setting');
    comparison = [comparison;rows]; %#ok<AGROW>
end
end

function [fits,reconstruction] = compareHuberFits(x,y,mask,split,A,controller,cfg)
% Fit both candidates twice on the same training data and select by the
% existing validation rule in each run. No test observations enter here.
cfg.huberMode = "on";
[withHuber,weighted] = fitBusCurves(x,y,mask,split,cfg);
cfg.huberMode = "off";
[binOnly,plain] = fitBusCurves(x,y,mask,split,cfg);
assert(isequal(weighted(:,{'Side','Curve'}),plain(:,{'Side','Curve'})), ...
    'Cannot compare weighting methods across different candidates.');
fits = weighted(:,{'Side','Curve'});
fits.HuberMAE_W = weighted.BalancedValidationMAE_W;
fits.BinOnlyMAE_W = plain.BalancedValidationMAE_W;
fits.DeltaMAE_W = fits.BinOnlyMAE_W-fits.HuberMAE_W;
fits.SelectedHuber = weighted.Selected;
fits.SelectedBinOnly = plain.Selected;

% Evaluate the selected model for each method on the same quarter-hours
% using exactly the counter inputs and coverage rule of the annual route.
[dcBalance,common] = historicalPowerInputs(A,controller);
assert(any(common),'No matched historical validation quarter-hours are available.');
reference = A.multi_ac_W(common);
predHuber = MultiPlus_model(dcBalance(common),withHuber,"dc_to_ac");
predBinOnly = MultiPlus_model(dcBalance(common),binOnly,"dc_to_ac");
assert(all(isfinite(predHuber) & isfinite(predBinOnly)), ...
    'Inverse comparison requires two finite predictions for every matched quarter-hour.');
huberMAE = mean(abs(predHuber-reference));
binOnlyMAE = mean(abs(predBinOnly-reference));
reconstruction = table(nnz(common),huberMAE,binOnlyMAE,binOnlyMAE-huberMAE, ...
    mean(abs(predBinOnly-predHuber)), ...
    'VariableNames',{'ValidationQuarters','HuberAC_MAE_W','BinOnlyAC_MAE_W', ...
    'DeltaMAE_W','MeanAbsPredictionChange_W'});
end

function [dcHist,common,dcVI,dcBus,counterPV_W] = historicalPowerInputs(A,controller)
% In 15-minute intervals, 1 kWh corresponds to 4000 W of mean power.
% API15 bat_dc_W is the reported power; the historical route uses net energy.
dcVI = A.multi_V.*A.multi_A;
dcBus = A.bat_dc_W-A.mppt_dc_W;
counterPV_W = ChargeController_model(A.mppt_yield_kWh*4000,controller);
dcHist = A.bat_net_kWh*4000-counterPV_W;
common = all(isfinite([A.multi_ac_W,dcVI,dcBus,dcHist]),2);
end

function [baseMask,busStable,lowCancel,phaseAC,phaseGross,phaseCancel] = busFitMask(M,cfg,adjacent)
% Both adjacent steps must be valid and belong to the same period.
    phaseAC = [M.multi_in1_W-M.multi_out1_W,M.multi_in2_W-M.multi_out2_W, ...
               M.multi_in3_W-M.multi_out3_W];
    phaseGross = sum(abs(phaseAC),2);
    phaseCancel = max(0,phaseGross-abs(sum(phaseAC,2)));
    busDC = M.bat_dc_W-M.mppt_dc_W;
    channels = [phaseAC,M.bat_dc_W,M.mppt_dc_W,busDC];
    finite = all(isfinite(channels),2);
    stepOK = adjacent(:) & finite(1:end-1) & finite(2:end) & ...
        all(abs(diff(channels))<=cfg.stableStep_W,2);
    busStable = [false;stepOK] & [stepOK;false];
    lowCancel = phaseCancel<=cfg.maxPhaseCancellation_W;
    baseMask = isfinite(M.multi_ac_W) & isfinite(busDC) & busStable & ...
        isfinite(phaseCancel) & lowCancel & abs(M.multi_ac_W)<=cfg.maxFitPower_W;
end

function plotCandidateFits(data,out,cfg)
% Both panels use the training observations used to fit their own branch.
% Display bins summarise the data; their size does not affect the fitted curves.
f = figure('Name','MultiPlus loss curves','Color','w','WindowStyle','normal', ...
    'Units','pixels','Position',[40 40 1600 900]);
layout = tiledlayout(f,1,2,'TileSpacing','compact','Padding','compact');
titles = ["Charging","Inverter operation"];
axesList = gobjects(2,1);
range = [0 0];
for side = 1:2
    ax = nexttile(layout,side);
    axesList(side) = ax;
    hold(ax,'on');
    d = data(side);
    power = d.TrainingPower_W;
    loss = d.TrainingLoss_W;
    scatter(ax,power/1000,loss,24,[0.42 0.44 0.46],'filled','MarkerFaceAlpha',0.42, ...
        'MarkerEdgeColor','none','HandleVisibility','off');
    maxPower = d.Power_W(end);
    binCount = max(1,ceil(maxPower/cfg.plotBinWidth_W));
    bin = min(1+floor(power/cfg.plotBinWidth_W),binCount);
    counts = accumarray(bin,1,[binCount 1]);
    medianPower = accumarray(bin,power,[binCount 1],@median,NaN);
    medianLoss = accumarray(bin,loss,[binCount 1],@median,NaN);
    show = counts>=5;
    med = plot(ax,medianPower(show)/1000,medianLoss(show),'o','MarkerSize',7, ...
        'MarkerFaceColor',[0.21 0.21 0.21],'MarkerEdgeColor','w','LineWidth',0.8,'LineStyle','none');
    quad = plot(ax,d.Power_W/1000,d.QuadraticLoss_W,'-','LineWidth',3.4,'Color',[0.70 0.27 0.02]);
    lin = plot(ax,d.Power_W/1000,d.LinearLoss_W,'--','LineWidth',2.8,'Color',[0.00 0.32 0.56]);
    sorted = sort(loss(:));
    pos = 1+(numel(sorted)-1)*[cfg.plotTailPct;100-cfg.plotTailPct]/100;
    low = floor(pos);
    extents = [sorted(low)+(pos-low).*(sorted(ceil(pos))-sorted(low)); ...
        medianLoss(show);d.LinearLoss_W(:);d.QuadraticLoss_W(:)];
    range = [min(range(1),min(extents)),max(range(2),max(extents))];
    title(ax,titles(side),'FontSize',26,'FontWeight','bold');
    xlim(ax,[0 ceil(maxPower/500)/2]); % nearest half-kW above fitted support
    ax.FontSize = 24;
    ax.TickDir = 'out';
    ax.GridAlpha = 0.14;
    grid(ax,'on');
end
xlabel(layout,'Net AC power magnitude [kW]','FontSize',26);
ylabel(layout,'Effective loss [W]','FontSize',26);
pad = max(5,0.06*diff(range));
limits = range+[-pad pad];
for side = 1:2
    ax = axesList(side);
    ylim(ax,limits);
    losses = data(side).TrainingLoss_W;
    outside = nnz(losses<limits(1) | losses>limits(2));
    if outside>0
        text(ax,0.03,0.96,sprintf('%d outside y-limits',outside),'Units','normalized', ...
            'VerticalAlignment','top','FontSize',18,'Color',[0.3 0.3 0.3]);
    end
end
point = plot(ax,NaN,NaN,'o','LineStyle','none','MarkerSize',10, ...
    'MarkerEdgeColor','none','MarkerFaceColor',[0.60 0.61 0.62]);
key = legend(ax,[point med lin quad],{'Training readings','Bin median','Linear','Quadratic'}, ...
    'Orientation','horizontal','NumColumns',4,'Box','off','FontSize',24);
key.ItemTokenSize = [42 22];
key.Layout.Tile = 'south';
if cfg.savePlots
    drawnow;
    stem = fullfile(out,"MultiPlus_initial_loss_curves");
    savefig(f,stem+".fig");
    exportgraphics(layout,stem+".png",'Resolution',300,'BackgroundColor','white');
    fprintf('Saved two-panel figure: %s\n',char(stem+".png"));
end
end

function R=binRow(split,pv,side,lo,hi,subset,x,y,lv,lb,can,spread,q)
a=abs(x(q)); b=lb(q); dc=y(q); nn=numel(a); eff=NaN; quart=nan(1,2);
if nn>0
    bs=sort(b); pos=1+(nn-1)*[.25 .75]; f=floor(pos); c=ceil(pos); quart=reshape(bs(f),1,[])+(pos-f).*reshape(bs(c)-bs(f),1,[]);
    % Ratio of summed signed port powers; only for actual conversion direction.
    if side==1&&all(dc>=0)&&sum(a)>0,eff=sum(dc)/sum(a);
    elseif side==-1&&all(dc<0)&&sum(-dc)>0,eff=sum(a)/sum(-dc);end
end
R=table(split,pv,side,lo,hi,subset,nn,median(a),median(b),mean(b),quart(1),quart(2),std(b),median(lv(q)),nnz(b<0),100*eff,median(can(q)),median(spread(q)), ...
    'VariableNames',{'Split','PVMode','Side','Lower_W','Upper_W','Subset','Samples','MedianAbsAC_W','MedianBusLoss_W','MeanBusLoss_W','Q25BusLoss_W','Q75BusLoss_W','StdBusLoss_W','MedianVEBusLoss_W','NegativeBusLoss','EnergyRatio_pct','MedianPhaseCancellation_W','MedianPhaseSpread_W'});
end
function [model,report,support,illustration]=fitBusCurves(x,y,baseMask,split,cfg)
% The first constrained solve uses bin weights alone for both branches.
% Further solves update residual weights using the configured Huber threshold.
if cfg.huberMode=="off"
    cfg.irlsIterations = 1;
end
base=struct('ChargeType',"affine",'DischargeType',"affine",'ChargeBreak_W',NaN,'DischargeBreak_W',NaN, ...
    'PfitMaxCharge_W',max(x(baseMask&split==1)),'PfitMaxDischarge_W',max(-x(baseMask&split==1)), ...
    'StandbyScale_W',cfg.standbyMax_W,'Coefficients',[],'ValidationScore_W',NaN,'Complexity',0,'Label',"");
assert(min(base.PfitMaxCharge_W,base.PfitMaxDischarge_W)>500,'Insufficient stable bidirectional support.');
assert(cfg.standbyFixed_W>=0&&cfg.standbyFixed_W<=cfg.standbyMax_W&&cfg.maxInverterEfficiency>=2/3&&cfg.maxInverterEfficiency<=1,'Invalid priors.');
c0=cfg.standbyFixed_W/cfg.standbyMax_W;loss=x-y;report=table();support=table(); selected=cell(2,1); valScores=zeros(2,1);
for side=1:2
    sg=3-2*side; a=sg*x; g=discretize(a,cfg.powerEdges_W); tr=false(size(x));va=tr;w=zeros(size(x));
    for k=1:numel(cfg.powerEdges_W)-1
        qt=baseMask&split==1&a>0&g==k;qv=baseMask&split==2&a>0&g==k;
        useTrain=nnz(qt)>=cfg.minBinTrain;
        useVal=useTrain&&nnz(qv)>=cfg.minBinValidation;
        support=[support;table(sideLabel(side),cfg.powerEdges_W(k),cfg.powerEdges_W(k+1),nnz(qt),nnz(qv),useTrain,useVal, ...
            'VariableNames',{'Side','Lower_W','Upper_W','TrainRows','ValidationRows','UsedForFit','UsedForSelection'})];
        if useTrain,tr=tr|qt;w(qt)=1/nnz(qt);end
        if useVal,va=va|qv;end
    end
    assert(nnz(tr)>100&&nnz(va)>50,'Too few supported bins for identification.');
    % Limits must reflect the actually included TRAIN samples, not omitted bins.
    mx=max(a(tr));assert(mx>500,'Supported bins do not cover high power.');
    if side==1
        base.PfitMaxCharge_W=mx;base.PvalMaxCharge_W=max(a(va));
    else
        base.PfitMaxDischarge_W=mx;base.PvalMaxDischarge_W=max(a(va));
    end
    % These identifiers keep the fitted MAT compatible with the public evaluator.
    kinds = ["affine","quadratic"];
    illustration(side).Side = sideLabel(side);
    illustration(side).TrainingPower_W = a(tr);
    illustration(side).TrainingLoss_W = loss(tr);
    illustration(side).Power_W = linspace(0,mx,501)';
    slopes = cell(2,1);
    candidates = cell(2,1);
    scores = zeros(2,1);
    for j = 1:numel(kinds)
        candidate = base;
        slopeCount = j; % One slope for linear, two endpoint slopes for quadratic.
        if side == 1
            candidate.ChargeType = kinds(j);
            columns = 2:(1+slopeCount);
        else
            candidate.DischargeType = kinds(j);
            columns = 3:(2+slopeCount); % The inactive charging branch has one column.
        end
        design = MultiPlus_model(x(tr),candidate,"basis");
        target = loss(tr) - design(:,1)*c0;
        if side == 1
            slopes{j} = robustBounded(design(:,columns),target,w(tr),zeros(slopeCount,1),ones(slopeCount,1),cfg);
        else
            slopes{j} = robustDischarge(design(:,columns),target,w(tr),candidate,columns,c0,cfg);
        end
        candidate.Coefficients = zeros(size(design,2),1);
        candidate.Coefficients(1) = c0;
        candidate.Coefficients(columns) = slopes{j};
        candidates{j} = candidate;

        predictedDC = MultiPlus_model(x(va),candidate);
        absError = abs(predictedDC-y(va));
        [~,~,bin] = unique(g(va));
        scores(j) = mean(accumarray(bin,absError,[],@mean));
        [~,curve] = MultiPlus_model(sg*illustration(side).Power_W,candidate);
        if j == 1
            illustration(side).LinearLoss_W = curve;
        else
            illustration(side).QuadraticLoss_W = curve;
        end
    end

    % Candidates are ordered by complexity. Freeze the choice before scoring test data.
    best = find(scores<=min(scores)*(1+cfg.simpleTolerance),1,'first');
    selected{side} = struct('kind',kinds(best),'coeff',slopes{best});
    valScores(side) = scores(best);
    matched = a>0 & isfinite(x) & isfinite(y);
    valNative = matched & split==2;
    testNative = matched & split==3;
    for j = 1:numel(kinds)
        valError = MultiPlus_model(x(valNative),candidates{j})-y(valNative);
        testError = MultiPlus_model(x(testNative),candidates{j})-y(testNative);
        % Signed DC error is predicted effective DC output minus measured effective DC.
        report = [report;table(sideLabel(side),kinds(j),NaN,mx,scores(j),j,j==best, ...
            string(mat2str(slopes{j}',8)),nnz(valNative),mean(abs(valError)), ...
            nnz(testNative),mean(abs(testError)),mean(testError), ...
            'VariableNames',{'Side','Family','Break_W','FitMax_W','BalancedValidationMAE_W', ...
            'Complexity','Selected','Coefficients','NativeValidationPairs','NativeValidationMAE_W', ...
            'NativeTestPairs','NativeTestMAE_W','NativeTestBias_W'})];
    end
end
report = addvars(report,displayFamily(report.Family),'After','Side','NewVariableNames','Curve');
model = base;
model.ChargeType = selected{1}.kind;
model.DischargeType = selected{2}.kind;
model.Coefficients = [c0;selected{1}.coeff;selected{2}.coeff];
model.Complexity = numel(model.Coefficients);
model.Label = displayFamily(model.ChargeType)+" / "+displayFamily(model.DischargeType);
model.ValidationScore_W = mean(valScores);
end

function label=displayFamily(kind)
label = replace(string(kind),"affine","linear");
end

function c=robustBounded(D,y,w,lo,hi,cfg)
% Huber IRLS, each bin contributes equal base weight. Exact bounded LS
% at each iteration by affine transformation to existing [0,1] solver.
active=hi>lo;Z=D(:,active).*(hi(active)-lo(active))';t=y-D*lo;u=zeros(nnz(active),1);
if ~any(active),c=lo;return;end
for k=1:cfg.irlsIterations
    if k==1,rw=ones(size(t));else,rw=min(1,cfg.huberDelta_W./max(abs(Z*u-t),eps));end
    wt=sqrt(w.*rw);next=boxLS(Z.*wt,t.*wt);
    if k>1&&norm(next-u,inf)<1e-7,u=next;break;end;u=next;
end
c=lo;c(active)=lo(active)+(hi(active)-lo(active)).*u;
end
function c=robustDischarge(D,y,w,C,ix,c0,cfg)
% Huber IRLS with the total-loss constraint, not a per-slope floor.
% The loss curve continues linearly above the largest training input.
% Finite-dimensional convex QP solved by enumerating active inequalities
% (one or two unknowns). Add exact worst-point cuts until feasible.
k=1/cfg.maxInverterEfficiency-1; mx=C.PfitMaxDischarge_W;
n=size(D,2); I=eye(n); c=ones(n,1);
% Nonnegative loss coefficients ensure L>=L0; terminal slope >=k ensures
% the envelope stays satisfied for all powers beyond mx.
A=[I;-I]; b=[zeros(n,1);-ones(n,1)];
terminal=zeros(1,n); terminal(end)=0.5;
A=[A;terminal];b=[b;k];
q=mx;
if k>0,q=[q;min(mx,cfg.standbyFixed_W/k)];end
q=unique(q(q>0));
B=MultiPlus_model(-q,C,"basis");
A=[A;B(:,ix)];b=[b;k*q-B(:,1)*c0];
for j=1:cfg.irlsIterations
    if j==1,rw=ones(size(y));else,rw=min(1,cfg.huberDelta_W./max(abs(D*c-y),eps));end
    wt=w.*rw; G=D'*(D.*wt);g=D'*(wt.*y);
    old=c;
    for cut=1:40
        c=smallQP(G,g,A,b);
        [gap,qworst]=minEnvelopeGap(C,ix,c0,c,k);
        if gap>=-cfg.envelopeTolerance_W,break;end
        B=MultiPlus_model(-qworst,C,"basis");
        A=[A;B(:,ix)];b=[b;k*qworst-B(:,1)*c0];
    end
    assert(gap>=-cfg.envelopeTolerance_W,'Continuous discharge envelope solver did not converge.');
    if j>1&&norm(c-old,inf)<1e-7,break;end
end
end
function [gap,qworst]=minEnvelopeGap(C,ix,c0,c,k)
% Evaluate both endpoints and any interior minimum of the fitted polynomial.
mx = C.PfitMaxDischarge_W;
powers = mx*[0;0.5;1];
design = MultiPlus_model(-powers,C,"basis");
values = design(:,1)*c0+design(:,ix)*c-k*powers;
alpha = 2*(values(3)+values(1)-2*values(2));
beta = values(3)-values(1)-alpha;
if alpha>0
    u = -beta/(2*alpha);
    if u>0 && u<1
        powers(end+1) = mx*u;
        values(end+1) = values(1)+u*(beta+alpha*u);
    end
end
[gap,index] = min(values);
qworst = powers(index);
end
function c=smallQP(G,g,A,b)
% Minimize c'*G*c/2-g'*c, A*c>=b; no Optimization Toolbox required.
% Enumerate independent active sets. With <=3 coefficients, this is small.
n=numel(g); scale=max(abs(G(:)));assert(scale>0,'Degenerate fit design.');
G=G/scale;g=g/scale;G=(G+G')/2+1e-13*eye(n);
rs=sqrt(sum(A.^2,2));keep=rs>0;
assert(all(b(~keep)<=1e-10),'Infeasible zero-row constraint.');
A=A(keep,:)./rs(keep);b=b(keep)./rs(keep);
tol=1e-11;
c=G\g;
if all(A*c>=b-tol),c=min(1,max(0,c));return;end
best=Inf;c=nan(n,1);
for j=1:min(n,size(A,1))
    sets=nchoosek(1:size(A,1),j);
    for h=1:size(sets,1)
        ii=sets(h,:); F=A(ii,:); K=[G F';F zeros(j)];
        if rcond(K)<1e-13,continue;end
        z=K\[g;b(ii)];v=z(1:n);
        if any(~isfinite(v))||any(A*v<b-tol),continue;end
        obj=.5*v'*G*v-g'*v;
        if obj<best,best=obj;c=v;end
    end
end
assert(all(isfinite(c)),'No feasible small-QP solution.');
c=min(1,max(0,c));
end
function Q=aggregateComparison(t,V,valid,goodStep)
% Integrate all model predictions and measured references on same support.
s=round(posixtime(t)*1000)/1000;base=floor(s(1)/900)*900;N=floor((s(end)-base)/900)+1;coverage=zeros(N,1);E=zeros(N,size(V,2));
i=find(goodStep&valid(1:end-1)&valid(2:end)&all(isfinite(V(1:end-1,:)),2)&all(isfinite(V(2:end,:)),2));
a=s(i);b=s(i+1);d=b-a;bin=floor((a-base)/900)+1;edge=base+bin*900;dur1=min(b,edge)-a;dur2=d-dur1;
va=V(i,:);vb=V(i+1,:);vm=va+(vb-va).*(dur1./d);z=dur2>0;
coverage=accumarray(bin,dur1,[N 1])+accumarray(bin(z)+1,dur2(z),[N 1]);
for j=1:size(V,2),E(:,j)=accumarray(bin,dur1.*(va(:,j)+vm(:,j))/2,[N 1])+accumarray(bin(z)+1,dur2(z).*(vm(z,j)+vb(z,j))/2,[N 1]);end
Complete=abs(coverage-900)<1e-4;E(~Complete,:)=NaN;Power_W=E/900;
Time=datetime(base+(0:N-1)'*900,'ConvertFrom','posixtime','TimeZone','UTC');Q=table(Time,coverage,Complete,Power_W);
end
function g=regime(x,c)
g=ones(size(x));g(x>c.idleBand_W&x<c.lowPowerBoundary_W)=2;g(x>=c.lowPowerBoundary_W)=3;
g(x<-c.idleBand_W&x>-c.lowPowerBoundary_W)=4;g(x<=-c.lowPowerBoundary_W)=5;
end
function c=boxLS(D,y)
% Exact small box-constrained LS, using scaled Gram matrix and active sets.
% Unconstrained optimum checked first. All-bound candidates always exist.
y=y(:);n=size(D,2);scale=sqrt(sum(D.^2,1))';assert(all(scale>0),'Empty fit column.');
Z=D./scale';G=Z'*Z;g=Z'*y;upper=scale;
v=Z\y;if all(v>=0&v<=upper),c=v./scale;return;end
best=Inf;c=zeros(n,1);
for k=0:3^n-1
    st=mod(floor(k./(3.^(0:n-1))),3)';free=st==0;fixed=~free;v=zeros(n,1);v(st==2)=upper(st==2);
    if any(free)
        rhs=g(free);if any(fixed),rhs=rhs-G(free,fixed)*v(fixed);end
        H=G(free,free);if rcond(H)<1e-12,v(free)=pinv(H)*rhs;else,v(free)=H\rhs;end
    end
    if any(~isfinite(v))||any(v< -1e-8|v>upper+1e-8),continue;end
    v=min(upper,max(0,v));q=v'*G*v-2*g'*v;
    if q<best,best=q;c=v./scale;end
end
end
function s=splitAt(t,c)
s=ones(numel(t),1);s(t>=c.validationStart)=2;s(t>=c.testStart)=3;
end
function R=metric(model,split,subset,y,p,m)
m=m&isfinite(y)&isfinite(p);a=y(m);b=p(m);e=b-a;mae=NaN;rmse=NaN;bias=NaN;r2=NaN;cor=NaN;
if ~isempty(e),mae=mean(abs(e));rmse=sqrt(mean(e.^2));bias=mean(e);if numel(a)>1&&std(a)>0,r2=1-sum(e.^2)/sum((a-mean(a)).^2);end;if numel(a)>1&&std(a)>0&&std(b)>0,C=corrcoef(a,b);cor=C(1,2);end;end
R=table(string(model),string(split),string(subset),nnz(m),mae,rmse,bias,r2,cor,'VariableNames',{'Model','Split','Subset','Samples','MAE_W','RMSE_W','Bias_W','R2','Correlation'});
end
function [a,b,h]=pairedIntegral(y,p,dt,z)
i=find(z);h=sum(dt(i))/3600;a=sum(dt(i).*(y(i)+y(i+1))/2)/3.6e6;b=sum(dt(i).*(p(i)+p(i+1))/2)/3.6e6;
end
function R=energyRow(split,label,ref,pred,q)
q=q&isfinite(ref)&isfinite(pred);a=ref(q);b=pred(q);if isempty(a),a=NaN;b=NaN;end;R=table(split,label,nnz(q),sum(a)/4000,sum(b)/4000,sum(b-a)/4000,sum(max(a,0))/4000,sum(max(b,0))/4000,sum(max(-a,0))/4000,sum(max(-b,0))/4000, ...
    'VariableNames',{'Split','Method','Bins','ReferenceNet_kWh','PredictedNet_kWh','NetError_kWh','ReferencePositive_kWh','PredictedPositive_kWh','ReferenceNegativeMagnitude_kWh','PredictedNegativeMagnitude_kWh'});
end
function m=sideMax(s,pc,pd)
if s==1,m=pc;else,m=pd;end
end
function saveFig(f,out,name,cfg)
if cfg.savePlots,savefig(f,fullfile(out,string(name)+".fig"));exportgraphics(f,fullfile(out,string(name)+".png"),'Resolution',160);end
end
function l=sideLabel(s)
if s==1,l="AC input";else,l="AC output";end
end

%% Local functions: native VRM inputs and thesis export
function M = readNativeMeasurements(path)
    % Phase cancellation and DC balance need individual physical channels.
    % The two aggregate power traces in Graph_Physical.fig cannot supply them.
    required = {'multi_ac_W','multi_dc_W','bat_dc_W','mppt_dc_W','mppt_input_W', ...
        'multi_A','mppt_A','bat_A','multi_V','mppt_V','bat_V', ...
        'multi_in1_W','multi_in2_W','multi_in3_W','multi_out1_W','multi_out2_W','multi_out3_W'};
    fields = [{'Time'},required];
    assert(ismember('measurements',who('-file',path)),'No native measurements in V6 VRM MAT.');
    data = load(path,'measurements');
    M = data.measurements;
    assert(istable(M) && ~isempty(M),'Native measurements table is empty. Rerun V6 acquisition and preprocessing.');
    missing = setdiff(fields,M.Properties.VariableNames,'stable');
    assert(isempty(missing),'Missing native channels: %s',strjoin(missing,', '));
    M = M(:,fields);
    assert(height(M)>=3 && isdatetime(M.Time) && ~isempty(M.Time.TimeZone) && ...
        ~any(isnat(M.Time)) && all(diff(M.Time)>seconds(0)), ...
        'Expected increasing zoned native timestamps with no duplicates.');
    M.Time.TimeZone = 'UTC';
    for k=1:numel(required)
        values = M.(required{k});
        assert(isnumeric(values) && iscolumn(values),'Invalid native power or sensor column: %s',required{k});
    end
    % All six phases, battery power, and controller output are used for fitting.
    fitChannels = {'multi_ac_W','bat_dc_W','mppt_dc_W','multi_in1_W','multi_in2_W', ...
        'multi_in3_W','multi_out1_W','multi_out2_W','multi_out3_W'};
    assert(any(all(isfinite(M{:,fitChannels}),2)),'No native rows with matched AC phases and bus powers.');
end

function T = thesisMetrics(t,apiTimes,cfg,model,candidates,support,native,quarters,api,mixed)
    T = table('Size',[0 5],'VariableTypes',{'string','double','string','string','string'}, ...
        'VariableNames',{'Key','Value','Unit','Display','Context'});
    % Row bounds follow the source of each result. The historical API record
    % may extend beyond the native acquisition at either end.
    first = t(1); last = t(end)+milliseconds(1);
    apiEnd = apiTimes(end)+minutes(15);
    periodStart = strings(0,1); periodEnd = strings(0,1);
    generated = utcStamp(datetime('now','TimeZone','UTC'));
    addDate("NativeFirstUTC",t(1)); addDate("NativeLastUTC",t(end));
    addDate("ValidationStartUTC",cfg.validationStart); addDate("TestStartUTC",cfg.testStart);
    add("NativeTimestamps",numel(t),"timestamps","%d","All native timestamps");
    add("NativeMedianSeconds",median(seconds(diff(t))),"s","%g","Median native timestamp spacing");
    add("StableStepW",cfg.stableStep_W,"W","%g","Maximum change to each adjacent reading");
    add("MinStepSeconds",cfg.validStep_s(1),"s","%g","Minimum valid sample spacing");
    add("MaxStepSeconds",cfg.validStep_s(2),"s","%g","Maximum valid sample spacing");
    add("MaxPhaseCancellationW",cfg.maxPhaseCancellation_W,"W","%g","Maximum simultaneous phase cancellation for fitting");
    add("NominalMultiPlusIdleW",cfg.multiNominalIdle_W,"W","%g","Nominal combined zero-load power of the three units");
    add("AssumedCerboW",cfg.cerboAssumed_W,"W","%g","Assumed Cerbo contribution");
    add("StandbyEffectiveW",model.StandbyEffective_W,"W","%.2f","Effective standby included once in the bus model");
    add("MaxDischargeEfficiencyPct",100*cfg.maxInverterEfficiency,"percent","%g","Configured maximum discharge efficiency");
    add("HuberEnabled",double(cfg.huberMode=="on"),"flag","%d","Residual reweighting during fitting");
    add("HuberDeltaW",cfg.huberDelta_W,"W","%g","Configured Huber threshold when enabled");
    add("SelectionTolerancePct",100*cfg.simpleTolerance,"percent","%g","Relative tolerance on best balanced validation MAE");
    prefixes = ["Charge","Discharge"];
    nextCoefficient = 2; % First coefficient stores effective idle divided by standby scale.
    for side=1:2
        label = sideLabel(side);
        prefix = prefixes(side);
        fit = candidates(candidates.Side==label & candidates.Selected,:);
        assert(height(fit)==1,'Expected one selected %s branch.',label);
        families = ["affine","quadratic"];
        [found,code] = ismember(fit.Family,families);
        assert(found,'Unknown selected branch type.');
        add(prefix+"Model",code,"model code","%d",displayFamily(fit.Family));
        add(prefix+"BreakW",NaN,"W","%.2f","No breakpoint in the fitted loss curve"); % Existing LaTeX key.
        numberOfCoefficients = code;
        for k = 1:numberOfCoefficients
            add(prefix+"Coefficient"+string(k),model.Coefficients(nextCoefficient),"1","%.8f", ...
                "Coefficient of half-power basis column "+string(k)+" in the selected "+displayFamily(fit.Family)+" branch");
            nextCoefficient = nextCoefficient+1;
        end
        add(prefix+"FitMaxW",fit.FitMax_W,"W","%.2f","Maximum fitted AC magnitude");
        add(prefix+"FitPairs",sum(support.TrainRows(support.Side==label & support.UsedForFit)), ...
            "pairs","%d","Native training pairs in bins used for fitting");
        add(prefix+"ValidationPairs",sum(support.ValidationRows(support.Side==label & support.UsedForSelection)), ...
            "pairs","%d","Native validation pairs in bins used for selection");
        add(prefix+"ValidationBalancedMAEW",fit.BalancedValidationMAE_W,"W","%.2f","MAE averaged equally over supported validation bins");
    end
    % Record the actual evaluation windows for the per-direction comparison.
    nativeEnd = last;
    for side = 1:2
        sideRows = candidates(candidates.Side==sideLabel(side),:);
        prefix = prefixes(side);
        first = min(max(t(1),cfg.validationStart),nativeEnd);
        last = min(max(first,cfg.testStart),nativeEnd);
        add(prefix+"NativeValidationPairs",sideRows.NativeValidationPairs(1),"pairs","%d","Matched signed AC and effective DC readings in this direction");
        for j = 1:height(sideRows)
            family = sideRows.Curve(j);
            key = prefix+upper(extractBefore(family,2))+extractAfter(family,1);
            add(key+"ValidationBalancedMAEW",sideRows.BalancedValidationMAE_W(j),"W","%.2f","Mean of power-bin MAEs used for selection");
            add(key+"NativeValidationMAEW",sideRows.NativeValidationMAE_W(j),"W","%.2f","MAE in effective DC over all matched readings in this direction");
        end
        first = min(max(t(1),cfg.testStart),nativeEnd);
        last = nativeEnd;
        add(prefix+"NativeTestPairs",sideRows.NativeTestPairs(1),"pairs","%d","Matched signed AC and effective DC readings in this direction");
        for j = 1:height(sideRows)
            family = sideRows.Curve(j);
            key = prefix+upper(extractBefore(family,2))+extractAfter(family,1);
            add(key+"NativeTestMAEW",sideRows.NativeTestMAE_W(j),"W","%.2f","MAE in effective DC over all matched readings in this direction");
            add(key+"NativeTestBiasW",sideRows.NativeTestBias_W(j),"W","%.2f","Mean predicted minus measured effective DC");
        end
    end
    first = min(max(t(1),cfg.testStart),last);
    row = native(native.Model=="DCBus" & native.Target=="DCBus" & native.Split=="Test" & native.Subset=="All",:);
    scores("TestNativeDC",row,"Forward bus DC on native matched readings");
    row = quarters(quarters.Model=="DCBus" & quarters.Split=="Test" & quarters.Subset=="Aggregation only",:);
    scores("TestQuarterAggregation",row,"Forward model at mean AC minus integrated native predictions");
    row = quarters(quarters.Model=="DCBus" & quarters.Split=="Test" & quarters.Subset=="Inverse from bus DC",:);
    scores("TestQuarterInverseAC",row,"Inverse AC from native mean bus DC on complete quarters");
    first = min(max(apiTimes(1),cfg.testStart),apiEnd); last = apiEnd;
    row = api(api.Model=="DCBus" & api.Split=="Test" & api.Subset=="Inverse counter bus DC",:);
    scores("TestCounterAC",row,"Inverse AC from historical counters on matched API quarters");
    row = mixed(mixed.Model=="DCBus" & mixed.Split=="Test" & mixed.Subset=="Both battery directions",:);
    scores("TestMixedCounterAC",row,"Inverse AC from counters on matched mixed-direction API quarters");
    assert(numel(unique(T.Key))==height(T),'Duplicate MultiPlus thesis result key.');
    T.PeriodStartUTC = periodStart;
    T.PeriodEndUTCExclusive = periodEnd;
    T.GeneratedUTC = repmat(generated,height(T),1);
    function scores(prefix,row,context)
        assert(height(row)==1,'Expected one metric row for %s.',prefix);
        add(prefix+"Samples",row.Samples,"observations","%d",context);
        add(prefix+"MAEW",row.MAE_W,"W","%.2f",context);
        add(prefix+"BiasW",row.Bias_W,"W","%.2f",context+" predicted minus measured");
    end
    function addDate(key,stamp)
        fmt = "d MMMM yyyy";
        if stamp~=dateshift(stamp,'start','day'), fmt = fmt+" HH:mm:ss.SSS"; end
        add(key,posixtime(stamp),"epoch seconds","%.3f",string(stamp,fmt,"en_US"));
    end
    function add(key,value,unit,fmt,context)
        display = "NA";
        if isfinite(value), display = string(sprintf(fmt,value)); end
        T(end+1,:) = {key,value,unit,display,context};
        periodStart(end+1,1) = utcStamp(first);
        periodEnd(end+1,1) = utcStamp(last);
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
