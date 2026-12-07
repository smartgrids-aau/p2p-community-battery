%% Charge-controller model identification and validation
% Purpose      Identify a PV-input to DC-output conversion model from paired
%              controller measurements and evaluate it at quarter-hour resolution.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Place beside ChargeController_model.m in ChargeController_Modelling
%              and run the complete script after VRM_API_preprocessing.m.
%              Section 1 controls file selection, fitting, plotting and export.
%              Set cfg.thresholdCheckOnly=true to compare training cutoffs on validation data.
% Input        VRM_Preprocessing/api_results/VRM_API_preprocessed.mat supplies
%              both API15 and the native controller measurements from this V6 run.
% Output       charge_controller_results/ChargeController_model_parameters.mat
%              contains SelectedModel for DC_PV_reconstruction.m. Detailed
%              evaluation tables are in ChargeController_identification_results.mat.
%              ChargeController_Output_Index.csv describes the diagnostic CSVs.
%              thesis_results/ChargeController_model_identification.csv supplies
%              the Chapter 4 values (LaTeX dataset name ChargeController).
%              The regular run includes the threshold comparison in both results
%              exports. Comparison-only mode writes the diagnostic CSV and exits.
%              ChargeController_candidate_fits.png compares the fitted curves
%              with their training measurements in charge_controller_results.
%              CandidateReport compares each family with and without a fixed
%              active loss. LossByInput audits reported input minus output.
% Conventions  Native readings are UTC point samples. API timestamps mark UTC
%              quarter-hour starts. Power is in W and energy in kWh. Observed
%              loss = input minus output. Prediction bias = predicted minus measured.
% Quality      Train, validation and test periods are chronological. Stability
%              can restrict fitting; model selection uses all active validation
%              pairs. Integration uses valid consecutive readings. A complete
%              quarter requires 900 seconds of coverage.
% AI support   AI tools assisted with restructuring, documenting data selection
%              and evaluation, indexing outputs and implementing the thesis export.
% API manual   https://vrm-api-docs.victronenergy.com/ (source measurements)
clearvars; clc; close all;

%% 1. Configure the analysis and select the preprocessed VRM file
cfg.selectFilesAgain = true; % true opens the MAT-file picker
cfg.validationStart = datetime(2026,9,29,'TimeZone','UTC');
cfg.testStart = datetime(2026,10,27,'TimeZone','UTC');
cfg.thresholdCheckOnly = false; % false publishes the complete model and threshold results for LaTeX
cfg.activeTrials_W = [25 50 100];       % training input cutoffs for the sensitivity table
cfg.lowPowerCheck_W = 350;              % additional training-only cutoff for the signed-loss check
cfg.stabilityTrials_W = [50 100 200 500]; % maximum adjacent changes to compare
cfg.fitStableOnly = true;
cfg.stableStep_W = 100;      % maximum change in either signal to each neighbour
cfg.validStep_s = [50 70];   % inclusive range for adjacent native samples
cfg.activeMin_W = 50;        % minimum PV input for an active operating point
cfg.simpleTolerance = 0.02;  % relative tolerance on best active validation MAE
cfg.makePlots = true;
cfg.savePlots = true;
cfg.showDetailedPlots = false; % also produce the native and quarter-hour diagnostic panels
cfg.writeCSV = true;         % diagnostic tables in charge_controller_results
cfg.writeThesisResults = true;
cfg.thesisResultsFolder = 'thesis_results'; % relative to the project folder

root = fileparts(mfilename('fullpath'));
assert(~isempty(root),'Save this script in ChargeController_Modelling before running it.');
projectFolder = fileparts(root);
inputFolder = fullfile(projectFolder,'VRM_Preprocessing','api_results');
source = fullfile(inputFolder,'VRM_API_preprocessed.mat');
if cfg.selectFilesAgain
    assert(usejava('desktop'),'Manual file selection requires MATLAB Desktop.');
    initial = inputFolder;
    if ~isfolder(initial), initial = projectFolder; end
    [file,folder] = uigetfile('*.mat','Select the quarter-hour VRM MAT containing API15', ...
        fullfile(initial,'VRM_API_preprocessed.mat'));
    if isequal(file,0), fprintf('Charge-controller identification cancelled.\n'); return; end
    source = fullfile(folder,file);
end
assert(isfile(source),'Missing %s. Run VRM_API_preprocessing.m first.',source);
assert(isfile(fullfile(root,'ChargeController_model.m')),'Place ChargeController_model.m beside this script.');
addpath(root);
out = fullfile(root,'charge_controller_results');
if ~isfolder(out), mkdir(out); end
fprintf('VRM stage input: %s\n', source);

%% 2. Read native operating points and separate the evaluation periods
available = who('-file',source);
assert(ismember('API15',available),'API15 missing from the selected quarter-hour VRM MAT.');
data = load(source,'API15','Metadata');
assert(isfield(data,'Metadata') && isfield(data.Metadata,'VRMRunID'), ...
    ['Selected VRM MAT lacks Metadata.VRMRunID: %s\n' ...
     'Check the selected path. To rebuild from the existing V6 acquisition, run %s.'], ...
    source,fullfile(projectFolder,'VRM_Preprocessing','VRM_API_preprocessing.m'));
vrmRunID = data.Metadata.VRMRunID;
fprintf('VRM run ID: %s\n',vrmRunID);
A = data.API15;
clear data
% The mppt_* names are the original fields at the VRM preprocessing interface.
assert(all(ismember({'Time','mppt_input_W','mppt_dc_W','mppt_yield_kWh'},A.Properties.VariableNames)), ...
    'API15 charge-controller channels missing.');
nativeSource = string(source);
M = readNativeSource(source);
t = M.Time;
assert(~isempty(t.TimeZone),'Native times must have a timezone.');
t.TimeZone = 'UTC';
assert(all(seconds(diff(t)) > 0),'Native times must be strictly increasing.');
x = M.mppt_input_W(:);  % PV input power in W
y = M.mppt_dc_W(:);     % measured DC output power in W
n = height(M);
assert(n > 2,'Insufficient native measurements.');
assert(cfg.validationStart < cfg.testStart,'Invalid chronological split.');
assert(numel(cfg.validStep_s)==2 && cfg.validStep_s(1)>0 && ...
    cfg.validStep_s(1)<=cfg.validStep_s(2) && cfg.validStep_s(2)<=900, ...
    'Set validStep_s to an increasing positive range within one quarter-hour.');

% Retain pairs where measured output exceeds input: removing them would
% select preferentially for observations that agree with the loss model.
paired = isfinite(x) & isfinite(y);
fprintf('Native controller input: %s\n',nativeSource);
fprintf('Native coverage (UTC): %s to %s, %d paired power readings.\n', ...
    string(t(1)),string(t(end)),nnz(paired));
valid = paired & x >= 0 & y >= 0;
active = valid & x >= cfg.activeMin_W;
dt = seconds(diff(t));
goodStep = dt >= cfg.validStep_s(1) & dt <= cfg.validStep_s(2);
split = ones(n,1);
split(t >= cfg.validationStart) = 2;
split(t >= cfg.testStart) = 3;
splitNames = ["Train","Validation","Test"];
% Recompute the threshold comparison from this run. Test observations stay
% outside the cutoff comparison and all its validation error calculations.
development = split < 3;
ThresholdSensitivity = compareTrainingCutoffs(t(development),x(development),y(development),cfg);
disp(ThresholdSensitivity);
if cfg.thresholdCheckOnly
    if cfg.writeCSV
        reportFile = fullfile(out,'ChargeController_ThresholdSensitivity.csv');
        writetable(ThresholdSensitivity,reportFile);
        fprintf('Threshold sensitivity saved in %s\n',reportFile);
    end
    fprintf('Set cfg.thresholdCheckOnly=false for the combined Chapter 4 thesis CSV.\n');
    return
end
% A stable point needs an acceptable change to both neighbours in the same split.
stable = stablePoints(x,y,valid,goodStep,split,cfg.stableStep_W);
fit = active & split==1;
if cfg.fitStableOnly, fit = fit & stable; end
val = active & split==2;
test = active & split==3;
assert(nnz(fit)>=200 && nnz(val)>=100 && nnz(test)>=100, ...
    'Not enough active data in train/validation/test. Check split dates and thresholds.');
pmax = max(x(fit));
assert(pmax > cfg.activeMin_W,'Invalid training input range.');

Quality = table();
for j = 1:3
    m = split==j;
    z = paired & m;
    row = table(splitNames(j),nnz(m),nnz(z),nnz(valid&m),nnz(active&m),nnz(stable&active&m), ...
        nnz(z&y>x),nnz(z&x<0),nnz(z&y<0),nnz(z&x==0&y~=0),nnz(active&m&x>pmax), ...
        'VariableNames',{'Split','Rows','Paired','NonnegativePairs','ActivePairs','StableActive', ...
        'NegativeMeasuredLoss','NegativeInput','NegativeOutput','ZeroInputNonzeroOutput','AboveFitRange'});
    Quality = [Quality;row]; %#ok<AGROW>
end
disp(Quality);

%% 3. Check agreement between available VRM measurement channels
% These residuals describe the source readings; they do not adjust the fit.
Consistency = table('Size',[0 5],'VariableTypes',{'string','double','double','double','double'}, ...
    'VariableNames',{'Channel','ActivePairs','Bias_W','MAE_W','RMSE_W'});
for field = ["mppt_tracker_residual_W","mppt_vi_residual_W","mppt_system_residual_W"]
    if ismember(field,string(M.Properties.VariableNames))
        residual = M.(field);
        values = residual(active & isfinite(residual));
        if ~isempty(values)
            Consistency(end+1,:) = {field,numel(values),mean(values),mean(abs(values)),sqrt(mean(values.^2))};
        end
    end
end
disp(Consistency);
% The signed loss is diagnostic. A sign-dependent cut would remove only
% one side of the measurement spread. Compare a power-only cutoff separately.
lossEdges_W = [0 50 100 130 200 300 350 500 1000 Inf];
% Optional same-device cross-checks. The archived figure has only the two
% power traces. Missing checks are reported with zero coverage.
nativeChecks = nan(height(M),2);
checkFields = ["mppt_tracker_residual_W","mppt_vi_residual_W"];
for k = 1:numel(checkFields)
    if ismember(checkFields(k),string(M.Properties.VariableNames))
        nativeChecks(:,k) = M.(checkFields(k));
    end
end
LossByInput = lossByInput("Native fitting pairs",x(fit),y(fit),lossEdges_W,nativeChecks(fit,:));
quarterTrain = A.Time>=t(1) & A.Time+minutes(15)<=cfg.validationStart ...
    & isfinite(A.mppt_input_W) & A.mppt_input_W>=0 & isfinite(A.mppt_dc_W) & A.mppt_dc_W>=0;
quarterChecks = nan(height(A),2);
if all(ismember({'mppt_V','mppt_A'},A.Properties.VariableNames))
    % Product of interval means is an approximate power check.
    quarterChecks(:,2) = A.mppt_dc_W-A.mppt_V.*A.mppt_A;
end
if ismember('Stats15',available)
    raw = load(source,'Stats15');
    trackers = {'MPPT_PVP0','MPPT_PVP1','MPPT_PVP2','MPPT_PVP3'};
    if istable(raw.Stats15) && all(ismember([{'Time'},trackers],raw.Stats15.Properties.VariableNames))
        [matched,idx] = ismember(A.Time,raw.Stats15.Time);
        quarterChecks(matched,1) = A.mppt_input_W(matched)-sum(raw.Stats15{idx(matched),trackers},2);
    end
    clear raw
end
LossByInput = [LossByInput; lossByInput("Historical quarter-hours", ...
    A.mppt_input_W(quarterTrain),A.mppt_dc_W(quarterTrain),lossEdges_W,quarterChecks(quarterTrain,:))];
disp(LossByInput);

%% 4. Fit loss curves on training data and select by validation error
% Fit observed loss (input minus output). Slopes constrained to [0,1] keep
% predicted output nondecreasing. For a fitted nonnegative fixed loss,
% the evaluator limits total loss to the available PV input.
[Candidates,Models,selectedIndex,finals] = fitLossModels(x,y,fit,val,cfg);
CandidateReport = table(string({Candidates.Type})',[Candidates.FitFixedLoss]', ...
    [Candidates.FixedLoss_W]',[Candidates.TrainRows]',[Candidates.ValidationMAE_W]', ...
    'VariableNames',{'Model','FitFixedLoss','FixedLoss_W','TrainRows','ValidationMAE_W'});
CandidateReport.FamilyFinalist = false(height(CandidateReport),1);
CandidateReport.FamilyFinalist(finals) = true;
CandidateReport.C1 = arrayfun(@(m)m.Coefficients(1),Candidates)';
CandidateReport.C2 = arrayfun(@second,Candidates)';

SelectedModel = Models(selectedIndex);
CandidateReport.Selected = false(height(CandidateReport),1);
CandidateReport.Selected(finals(selectedIndex)) = true;
fprintf('Selected model: %s\n',char(SelectedModel.Type));
disp(CandidateReport);

%% 5. Evaluate native predictions on each chronological period
% Validation and test metrics include all active pairs, even when only
% stable active training pairs were used to fit the model.
P = nan(n,numel(Models));
Performance = table();
EnergyPerformance = table();
subsets = ["all paired nonnegative","active","stable active","dynamic active"];
masks = [valid,active,active&stable,active&~stable];
for j = 1:numel(Models)
    P(:,j) = ChargeController_model(x,Models(j));
    for s = 1:3
        for u = 1:numel(subsets)
            m = masks(:,u) & split==s;
            row = metrics(Models(j).Type,splitNames(s),subsets(u),y,P(:,j),m);
            Performance = [Performance;row]; %#ok<AGROW>
        end
        % Integrate across complete adjacent sample segments in the same split.
        z = valid(1:end-1) & valid(2:end) & goodStep & split(1:end-1)==s & split(2:end)==s;
        [et,ep,h] = pairedIntegral(y,P(:,j),dt,z);
        row = table(Models(j).Type,splitNames(s),nnz(z),h,et,ep,ep-et,100*safeDiv(ep-et,et), ...
            'VariableNames',{'Model','Split','ValidSegments','Hours','Measured_kWh','Predicted_kWh','Error_kWh','Error_pct'});
        EnergyPerformance = [EnergyPerformance;row]; %#ok<AGROW>
    end
end
disp(Performance(Performance.Split=="Test",:));
disp(EnergyPerformance);

%% 6. Evaluate the selected model at the simulation resolution
% Compare two operations: integrate the native predictions, or first average
% the measured input over a quarter and apply the model once to that mean.
Q = aggregateQuarters(t,[x,y,P(:,selectedIndex)],valid,goodStep);
Q.Complete = abs(Q.Coverage_s-900)<1e-4;
Q.Input_W = Q.Input_kWh*4000;
Q.Output_W = Q.Output_kWh*4000;
Q.ModelNativeMean_W = Q.ModelNative_kWh*4000;
Q.ModelMeanInput_W = ChargeController_model(Q.Input_W,SelectedModel);
Q.ModelMeanInput_kWh = Q.ModelMeanInput_W/4000;
Q.AggregationDifference_kWh = Q.ModelMeanInput_kWh-Q.ModelNative_kWh;
Q.Test = Q.Time>=cfg.testStart;
QuarterPerformance = table();
for s = 2:3
    if s==2
        z = Q.Complete & Q.Time>=cfg.validationStart & Q.Time+minutes(15)<=cfg.testStart;
    else
        z = Q.Complete & Q.Test;
    end
    QuarterPerformance = [QuarterPerformance; ...
        metrics(SelectedModel.Type,splitNames(s),"Native predictions integrated",Q.Output_W,Q.ModelNativeMean_W,z); ...
        metrics(SelectedModel.Type,splitNames(s),"Model at mean input",Q.Output_W,Q.ModelMeanInput_W,z); ...
        metrics(SelectedModel.Type,splitNames(s),"Aggregation only",Q.ModelNativeMean_W,Q.ModelMeanInput_W,z)]; %#ok<AGROW>
end
disp(QuarterPerformance);

%% 7. Check the historical VRM power and yield inputs
% PVP reports input power. Convert dYU (kWh per quarter) to mean W. The
% constant yield benchmark is fitted on API training quarters only. Both
% channels come from the same controller and share a measurement boundary.
at = A.Time;
assert(~isempty(at.TimeZone),'API15 timestamps require a timezone.');
at.TimeZone = 'UTC';
ax = A.mppt_input_W;
ay = A.mppt_dc_W;
ae = A.mppt_yield_kWh*4000;
apiValid = isfinite(ax) & isfinite(ay) & isfinite(ae) & ax>=0 & ay>=0 & ae>=0;
apiTrain = apiValid & at>=t(1) & at+minutes(15)<=cfg.validationStart;
apiVal = apiValid & at>=cfg.validationStart & at+minutes(15)<=cfg.testStart;
apiTest = apiValid & at>=cfg.testStart & at+minutes(15)<=t(end);
assert(any(apiTrain) && sum(ae(apiTrain))>0,'Missing API training data for yield benchmark.');
etaYield = max(0,min(1,sum(ay(apiTrain))/sum(ae(apiTrain))));
APIEvaluation = table(at,ax,ay,ae,ChargeController_model(ax,SelectedModel), ...
    ChargeController_model(ae,SelectedModel),etaYield*ae,apiValid,'VariableNames', ...
    {'Time','Input_W','Output_W','YieldEquivalent_W','ModelFromInput_W','ModelFromYield_W','ConstantYield_W','Valid'});

APIComparison = table();
APIEnergy = table();
APICandidateComparison = table();
APICandidateEnergy = table();
apiSplit = [apiTrain,apiVal,apiTest];
for s = 1:3
    z = apiSplit(:,s);
    for j = 1:numel(Models)
        for inputKind = ["PVP","dYU"]
            v = ax;
            if inputKind=="dYU", v = ae; end
            pred = ChargeController_model(v,Models(j));
            m = z & isfinite(pred);
            row = metrics(Models(j).Type,splitNames(s),inputKind,ay,pred,m);
            APICandidateComparison = [APICandidateComparison;row]; %#ok<AGROW>
            a = sum(ay(m))/4000;
            b = sum(pred(m))/4000;
            row = table(Models(j).Type,splitNames(s),inputKind,nnz(m),a,b,b-a,100*safeDiv(b-a,a), ...
                'VariableNames',{'Model','Split','Input','Bins','Measured_kWh','Predicted_kWh','Error_kWh','Error_pct'});
            APICandidateEnergy = [APICandidateEnergy;row]; %#ok<AGROW>
        end
    end
    for field = ["Input_W","ModelFromInput_W","ModelFromYield_W","ConstantYield_W"]
        ref = ay;
        if field=="Input_W", ref = ae; end  % This comparison checks the two inputs.
        v = APIEvaluation.(field);
        m = z & isfinite(v) & isfinite(ref);
        row = metrics(SelectedModel.Type,splitNames(s),field,ref,v,m);
        APIComparison = [APIComparison;row]; %#ok<AGROW>
        a = sum(ref(m))/4000;
        b = sum(v(m))/4000;
        row = table(splitNames(s),field,nnz(m),a,b,b-a,100*safeDiv(b-a,a), ...
            'VariableNames',{'Split','Method','Bins','Reference_kWh','Candidate_kWh','Error_kWh','Error_pct'});
        APIEnergy = [APIEnergy;row]; %#ok<AGROW>
    end
end
fprintf('Training-only constant yield benchmark: %.5f %%\n',100*etaYield);
disp(APIComparison); disp(APIEnergy); disp(APICandidateComparison); disp(APICandidateEnergy);

% Diagnostic only: pair the native quarter with an API quarter at each offset.
ShiftAudit = table();
for shift = -2:2
    [found,ix] = ismember(Q.Time+minutes(15*shift),at);
    q = find(found & Q.Complete);
    a = ix(q);
    for field = ["input","output"]
        if field=="input"
            ref = Q.Input_W(q); cand = ax(a);
        else
            ref = Q.Output_W(q); cand = ay(a);
        end
        row = metrics("Native vs API","All",field,ref,cand,isfinite(ref)&isfinite(cand));
        row.ShiftMinutes = shift*15;
        ShiftAudit = [ShiftAudit;row]; %#ok<AGROW>
    end
end
disp(ShiftAudit);

%% 8. Summarise test performance by operating power
PowerBins = table();
edges = [0 50 100 250 500 1000 2000 3000 4000 5000 6000 8000 10000 Inf];
prediction = P(:,selectedIndex);
for j = 1:numel(edges)-1
    m = test & x>=edges(j) & x<edges(j+1);
    if ~any(m), continue; end
    row = table(edges(j),edges(j+1),nnz(m),sum(y(m))/sum(x(m)),sum(prediction(m))/sum(x(m)), ...
        mean(abs(prediction(m)-y(m))),mean(prediction(m)-y(m)), ...
        'VariableNames',{'Lower_W','Upper_W','Samples','MeasuredRatio','ModelRatio','MAE_W','Bias_W'});
    PowerBins = [PowerBins;row]; %#ok<AGROW>
end
disp(PowerBins);

%% 9. Save downstream parameters, evaluation reports and Chapter 4 results
Metadata = struct('Source',source,'NativeSource',nativeSource,'VRMRunID',vrmRunID, ...
    'Method','Effective paired native power model; no sensor calibration', ...
    'Selection','Active validation MAE; prefer zero term within family, then linear finalist within tolerance', ...
    'Integration','Trapezoidal point-sample assumption on valid consecutive segments', ...
    'YieldBenchmark',etaYield,'InputUnit','W','OutputUnit','W','FitRange_W',[0 pmax]);
ThesisMetrics = thesisMetrics(t,cfg,SelectedModel,Quality,Performance,EnergyPerformance, ...
    QuarterPerformance,Q,APIComparison,APIEnergy,etaYield,ThresholdSensitivity,CandidateReport,LossByInput);

% The parameter file is the downstream interface. The full results MAT also
% records the data behind each Chapter 4 value. CSV file names retain the
% report variable names so each exported table can be traced to that MAT.
names = ["CandidateReport","Quality","Consistency","Performance","EnergyPerformance", ...
    "QuarterPerformance","APIComparison","APIEnergy","APICandidateComparison", ...
    "APICandidateEnergy","ShiftAudit","PowerBins","ThresholdSensitivity","LossByInput"];
tables = {CandidateReport,Quality,Consistency,Performance,EnergyPerformance,QuarterPerformance, ...
    APIComparison,APIEnergy,APICandidateComparison,APICandidateEnergy,ShiftAudit,PowerBins,ThresholdSensitivity,LossByInput};
descriptions = ["Fit parameters and validation score per candidate","Native sample counts by split", ...
    "Agreement between available VRM channels","Native prediction errors","Integrated native energy errors", ...
    "Fully observed native quarters","Selected model on historical API inputs","Historical API energy totals", ...
    "All finalists on historical API inputs","Historical API energy totals by finalist", ...
    "Native and historical timing comparison","Active test errors by input power", ...
    "Training thresholds compared on common validation data","Signed input minus output loss by PV input range"];
OutputIndex = table("ChargeController_"+names(:)+".csv",names(:),descriptions(:), ...
    'VariableNames',{'File','MATVariable','Description'});
if cfg.writeCSV
    for j = 1:numel(tables)
        writetable(tables{j},fullfile(out,OutputIndex.File(j)));
    end
else
    OutputIndex = OutputIndex([],:);
end

thesisFile = 'ChargeController_model_identification.csv';
thesisFolder = fullfile(projectFolder,cfg.thesisResultsFolder);
if cfg.writeThesisResults
    OutputIndex(end+1,:) = {string(fullfile(cfg.thesisResultsFolder,thesisFile)), ...
        "ThesisMetrics","Chapter 4 values (path relative to project root)"};
end
save(fullfile(out,'ChargeController_model_parameters.mat'), ...
    'SelectedModel','Models','Candidates','etaYield','Metadata','cfg');
save(fullfile(out,'ChargeController_identification_results.mat'),'SelectedModel','Models', ...
    'CandidateReport','Quality','Consistency','Performance','EnergyPerformance','QuarterPerformance', ...
    'APIComparison','APIEnergy','APICandidateComparison','APICandidateEnergy','ShiftAudit','PowerBins', ...
    'Q','APIEvaluation','Metadata','cfg','ThesisMetrics','ThresholdSensitivity','LossByInput','OutputIndex','-v7.3');
if cfg.writeThesisResults
    publishThesisResults(ThesisMetrics,thesisFolder,thesisFile);
end
if cfg.writeCSV
    writetable(OutputIndex,fullfile(out,'ChargeController_Output_Index.csv'));
end
fprintf('Charge-controller parameters and reports saved in %s\n',out);

%% 10. Compare the candidate loss curves with their training measurements
if cfg.makePlots
    fig = figure('Name','Charge-controller candidate fits','Color','w', ...
        'Units','centimeters','Position',[2 2 17 10]);
    layout = tiledlayout(fig,1,1,'TileSpacing','compact','Padding','compact');
    ax = nexttile(layout);
    hold(ax,'on');
    fitInput_W = x(fit);
    fitLoss_W = fitInput_W - y(fit);
    points = plot(ax,fitInput_W/1000,fitLoss_W,'.','MarkerSize',3, ...
        'Color',[0.70 0.70 0.70],'DisplayName','Training measurements');

    % Display one finalist per family over the observed training input range.
    inputCurve_W = linspace(min(fitInput_W),max(fitInput_W),500)';
    families = ["linear","quadratic"];
    labels = ["Linear","Quadratic"];
    colours = [0.00 0.32 0.56; 0.70 0.27 0.02];
    styles = {'--','-'};
    curveHandles = gobjects(numel(Models),1);
    % Keep dashed curves visible where they coincide with the solid curve.
    kinds = string({Models.Type});
    drawOrder = [find(kinds=="quadratic"), find(kinds~="quadratic")];
    for j = drawOrder
        k = find(families == kinds(j),1);
        label = labels(k);
        width = 1.6;
        if j == selectedIndex
            label = label + " (selected)";
            width = 2.2;
        end
        [~,lossCurve_W] = ChargeController_model(inputCurve_W,Models(j));
        curveHandles(j) = plot(ax,inputCurve_W/1000,lossCurve_W,styles{k}, ...
            'Color',colours(k,:),'LineWidth',width,'DisplayName',char(label));
    end
    xlabel(ax,'PV input power [kW]');
    ylabel(ax,'PV input minus DC output [W]');
    xlim(ax,[0 10.2]);
    grid(ax,'on');
    ax.GridAlpha = 0.12;
    ax.FontSize = 10;
    % A legend-only point makes the grey symbol legible at print size.
    legendPoint = plot(ax,NaN,NaN,'.','MarkerSize',5*points.MarkerSize, ...
        'Color',points.Color,'DisplayName',points.DisplayName);
    legendHandles = [legendPoint; curveHandles];
    legendLabels = string(get(legendHandles,'DisplayName'));
    % Add two em spaces between entries; the final label needs no padding.
    legendLabels(1:end-1) = legendLabels(1:end-1) + string(repmat(char(8195),1,2));
    lgd = legend(ax,legendHandles,legendLabels,'Orientation','horizontal', ...
        'NumColumns',numel(legendHandles),'Interpreter','none','Box','off','FontSize',10);
    lgd.Layout.Tile = 'south';
    if cfg.savePlots
        savefig(fig,fullfile(out,'ChargeController_candidate_fits.fig'));
        exportgraphics(fig,fullfile(out,'ChargeController_candidate_fits.png'),'Resolution',300);
    end
end

%% 11. Optional native and quarter-hour diagnostic panels
if cfg.makePlots && cfg.showDetailedPlots
    f1 = figure('Name','Charge controller native model comparison','Color','w', ...
        'Units','pixels','Position',[40 40 1600 900]);
    tiledlayout(2,2,'TileSpacing','compact','Padding','compact');
    % Thin only the displayed scatter points. Metrics above use all samples.
    z = find(test);
    z = z(1:max(1,ceil(numel(z)/15000)):end);
    p = linspace(0,max(x(valid)),400)';
    nexttile;
    scatter(x(z),x(z)-y(z),5,'.'); hold on;
    for j = 1:numel(Models)
        [~,loss] = ChargeController_model(p,Models(j));
        plot(p,loss,'LineWidth',1.6);
    end
    grid on; xlabel('PV input [W]'); ylabel('Loss [W]');
    legend(["Test samples",string({Models.Type})],'Location','eastoutside');
    nexttile;
    scatter(x(z),100*y(z)./x(z),5,'.'); hold on;
    for j = 1:numel(Models)
        v = ChargeController_model(p,Models(j));
        plot(p(2:end),100*v(2:end)./p(2:end),'LineWidth',1.6);
    end
    grid on; xlabel('PV input [W]'); ylabel('Effective efficiency [%]');
    nexttile;
    scatter(y(z),prediction(z),5,'.'); hold on;
    lim = [min([y(z);prediction(z)]) max([y(z);prediction(z)])];
    plot(lim,lim,'k--'); axis equal; grid on;
    xlabel('Measured output [W]'); ylabel('Predicted output [W]');
    nexttile;
    scatter(CandidateReport.FixedLoss_W,CandidateReport.ValidationMAE_W,40,'filled');
    grid on; xlabel('Fitted fixed loss [W]'); ylabel('Validation active MAE [W]');

    f2 = figure('Name','Charge controller 15-minute validation','Color','w', ...
        'Units','pixels','Position',[40 40 1600 900]);
    tiledlayout(2,2,'TileSpacing','compact','Padding','compact');
    z = Q.Complete & Q.Test;
    nexttile;
    scatter(Q.Output_W(z),Q.ModelMeanInput_W(z),6,'.');
    grid on; xlabel('Integrated output [W]'); ylabel('Model at mean input [W]');
    nexttile;
    scatter(Q.Input_W(z),1000*Q.AggregationDifference_kWh(z),6,'.');
    grid on; xlabel('Mean input [W]'); ylabel('Aggregation difference [Wh]');
    nexttile;
    plot(at(apiTest),cumsum((APIEvaluation.ModelFromYield_W(apiTest)-ay(apiTest))/4000)); hold on;
    plot(at(apiTest),cumsum((APIEvaluation.ConstantYield_W(apiTest)-ay(apiTest))/4000));
    grid on; ylabel('Cumulative error [kWh]');
    legend('Native model from yield','Training constant yield','Location','eastoutside');
    nexttile;
    scatter(ae(apiTest),ay(apiTest),6,'.'); hold on;
    plot(p,ChargeController_model(p,SelectedModel),'LineWidth',1.5);
    grid on; xlabel('Yield-equivalent power [W]'); ylabel('API DC output [W]');
    if cfg.savePlots
        savefig(f1,fullfile(out,'ChargeController_native.fig'));
        exportgraphics(f1,fullfile(out,'ChargeController_native.png'),'Resolution',300);
        savefig(f2,fullfile(out,'ChargeController_quarter.fig'));
        exportgraphics(f2,fullfile(out,'ChargeController_quarter.png'),'Resolution',300);
    end
end

%% Local functions: native VRM input
function M = readNativeSource(path)
    required = {'Time','mppt_input_W','mppt_dc_W'};
    assert(ismember('measurements',who('-file',path)),'V6 VRM MAT has no native measurements.');
    data = load(path,'measurements');
    M = data.measurements;
    assert(istable(M) && ~isempty(M) && all(ismember(required,M.Properties.VariableNames)), ...
        'Native measurements are empty or lack the paired controller channels.');
    assert(isdatetime(M.Time) && iscolumn(M.Time) && ~isempty(M.Time.TimeZone) && ...
        ~any(isnat(M.Time)) && all(diff(M.Time)>seconds(0)),'Expected increasing, zoned native timestamps.');
    assert(isnumeric(M.mppt_input_W) && iscolumn(M.mppt_input_W) && ...
        isnumeric(M.mppt_dc_W) && iscolumn(M.mppt_dc_W) && any(isfinite(M.mppt_input_W)&isfinite(M.mppt_dc_W)), ...
        'No paired numeric native PV input and DC output readings were found.');
end

function [Candidates,Models,selectedIndex,finals] = fitLossModels(x,y,fit,val,cfg)
    % Fit both families to the same signed training losses. The evaluator
    % caps loss at PV input when scoring each variant on active validation data.
    p = x(fit);
    target = p-y(fit);
    pmax = max(p);
    Candidates = struct('Type',{},'PfitMax_W',{},'Coefficients',{}, ...
        'FitFixedLoss',{},'FixedLoss_W',{},'ValidationMAE_W',{},'TrainRows',{});
    finals = [];
    for kind = ["linear","quadratic"]
        D = lossBasis(p,kind,pmax);
        if rank(D)<size(D,2), continue; end
        model = struct('Type',kind,'PfitMax_W',pmax,'Coefficients',boxLS(D,target), ...
            'FitFixedLoss',false,'FixedLoss_W',0,'ValidationMAE_W',NaN,'TrainRows',numel(p));
        first = numel(Candidates)+1;
        model.ValidationMAE_W = mean(abs(ChargeController_model(x(val),model)-y(val)));
        Candidates(first) = model;

        % Centering eliminates a free intercept from least squares. If its
        % optimum is negative, the constrained optimum is the zero-intercept fit.
        centeredD = D-mean(D,1);
        if rank(centeredD)==size(D,2)
            slopes = boxLS(centeredD,target-mean(target));
            intercept = mean(target-D*slopes);
            model.FitFixedLoss = true;
            if intercept>0
                model.Coefficients = slopes;
                model.FixedLoss_W = intercept;
            end
            model.ValidationMAE_W = mean(abs(ChargeController_model(x(val),model)-y(val)));
            Candidates(end+1) = model; %#ok<AGROW>
        end
        variants = first:numel(Candidates);
        score = [Candidates(variants).ValidationMAE_W];
        prefer = find(score<=min(score)*(1+cfg.simpleTolerance)+1e-10,1);
        finals(end+1) = variants(prefer); %#ok<AGROW>
    end
    assert(~isempty(finals),'No model candidates could be fitted.');
    Models = Candidates(finals);
    scores = [Models.ValidationMAE_W];
    selectedIndex = find(scores<=min(scores)*(1+cfg.simpleTolerance)+1e-10,1);
end

function R = lossByInput(source,pin,pout,edges,checks)
    % No sign-based filtering. The median is taken over all pairs in each bin.
    loss = pin-pout;
    rows = numel(edges)-1;
    pairs = zeros(rows,1);
    negative = zeros(rows,1);
    medianLoss = nan(rows,1);
    checkPairs = zeros(rows,2);
    medianAbsCheck = nan(rows,2);
    for j = 1:rows
        inside = pin>=edges(j) & pin<edges(j+1);
        pairs(j) = nnz(inside);
        neg = inside & loss<0;
        negative(j) = nnz(neg);
        for k = 1:2
            observed = neg & isfinite(checks(:,k));
            checkPairs(j,k) = nnz(observed);
            if any(observed), medianAbsCheck(j,k) = median(abs(checks(observed,k))); end
        end
        if pairs(j)>0, medianLoss(j) = median(loss(inside)); end
    end
    R = table(repmat(source,rows,1),edges(1:end-1)',edges(2:end)',pairs,negative, ...
        100*negative./pairs,medianLoss,'VariableNames',{'Source','Lower_W', ...
        'UpperExclusive_W','Pairs','NegativePairs','Negative_pct','MedianSignedLoss_W'});
    R.NegTrackerPairs = checkPairs(:,1);
    R.NegMedianAbsInputMinusTrackers_W = medianAbsCheck(:,1);
    R.NegVIPairs = checkPairs(:,2);
    R.NegMedianAbsOutputMinusVI_W = medianAbsCheck(:,2);
end

function stable = stablePoints(x,y,valid,goodStep,split,limit)
    stablePair = goodStep & valid(1:end-1) & valid(2:end) & diff(split)==0 ...
        & abs(diff(x)) <= limit & abs(diff(y)) <= limit;
    stable = [false; stablePair] & [stablePair; false];
end

function R = compareTrainingCutoffs(t,x,y,cfg)
    % Vary one threshold at a time. Every candidate sees the same active
    % validation points and the same complete validation quarters, including nights.
    train = t < cfg.validationStart;
    valid = isfinite(x) & x>=0 & isfinite(y) & y>=0;
    spacing = seconds(diff(t));
    goodStep = spacing>=cfg.validStep_s(1) & spacing<=cfg.validStep_s(2);
    trainActive = train & valid & x>=cfg.activeMin_W;
    val = ~train & valid & x>=cfg.activeMin_W;
    assert(nnz(trainActive)>=200 && nnz(val)>=100,'Too few active training or validation samples.');
    powers = sort(x(trainActive));
    highMin = powers(ceil(0.8*numel(powers))); % upper fifth of baseline active training inputs (including ties)
    high = trainActive & x>=highMin;
    valTimes = t(~train);
    valSpacing = seconds(diff(valTimes));
    valGoodStep = valSpacing>=cfg.validStep_s(1) & valSpacing<=cfg.validStep_s(2);

    validateattributes(cfg.activeTrials_W,{'numeric'},{'real','finite','nonnegative'});
    validateattributes(cfg.stabilityTrials_W,{'numeric'},{'real','finite','nonnegative'});
    limits = unique([cfg.stabilityTrials_W(:); cfg.stableStep_W]);
    validateattributes(cfg.lowPowerCheck_W,{'numeric'},{'scalar','real','finite','nonnegative'});
    activeLimits = setdiff([cfg.activeTrials_W(:); cfg.lowPowerCheck_W],cfg.activeMin_W);
    referenceStep = cfg.stableStep_W;
    if ~cfg.fitStableOnly, referenceStep = Inf; end
    % Columns: minimum input, maximum adjacent change, require valid neighbours.
    % The all-active control also includes points without two valid neighbours.
    scenarios = [repmat(cfg.activeMin_W,numel(limits),1),limits,ones(numel(limits),1); ...
        cfg.activeMin_W,Inf,0; ...
        activeLimits,repmat([referenceStep,double(cfg.fitStableOnly)],numel(activeLimits),1)];
    modelTypes = ["linear","quadratic"];
    scoreFields = {'LinearMAE_W','QuadraticMAE_W'};
    R = table();
    for j = 1:size(scenarios,1)
        activeMin = scenarios(j,1);
        stepLimit = scenarios(j,2);
        activeTrain = train & valid & x>=activeMin;
        fit = activeTrain;
        requireNeighbours = logical(scenarios(j,3));
        if requireNeighbours
            fit = fit & stablePoints(x,y,valid,goodStep,train,stepLimit);
        end
        row = table(activeMin,stepLimit,nnz(fit),100*safeDiv(nnz(fit),nnz(activeTrain)), ...
            highMin,100*nnz(fit&high)/nnz(high),cfg.activeMin_W,nnz(val),"",NaN,NaN,NaN,NaN,NaN, ...
            'VariableNames',{'TrainActiveMin_W','StableStep_W','FitSamples','RetainedActive_pct', ...
            'HighInputMin_W','RetainedHighInput_pct','ValidationActiveMin_W','ValidationActivePairs', ...
            'Model','FixedLoss_W','ValidationMAE_W','ValidationBias_W','CompleteValidationQuarters','QuarterEnergyError_pct'});
        row.RequireNeighbours = requireNeighbours;
        row.SelectedSetting = activeMin==cfg.activeMin_W && requireNeighbours==cfg.fitStableOnly ...
            && stepLimit==referenceStep;
        row.LinearMAE_W = NaN;
        row.QuadraticMAE_W = NaN;
        if nnz(fit)>=200 && max(x(fit))>activeMin
            [~,models,index] = fitLossModels(x,y,fit,val,cfg);
            % Each score is the validation MAE for that family finalist.
            [~,columns] = ismember(string({models.Type}),modelTypes);
            row{1,scoreFields(columns)} = [models.ValidationMAE_W];
            model = models(index);
            err = ChargeController_model(x(val),model)-y(val);
            row.Model = model.Type;
            row.FixedLoss_W = model.FixedLoss_W;
            row.ValidationMAE_W = mean(abs(err));
            row.ValidationBias_W = mean(err);
            % Reproduce the annual time step: apply the fitted curve once to
            % each quarter's mean input; integrate the measured output for reference.
            v = x(~train);
            native = [v,y(~train),ChargeController_model(v,model)];
            Q = aggregateQuarters(valTimes,native,valid(~train),valGoodStep);
            complete = abs(Q.Coverage_s-900)<1e-4;
            measured = sum(Q.Output_kWh(complete));
            predicted = sum(ChargeController_model(Q.Input_kWh(complete)*4000,model))/4000;
            row.CompleteValidationQuarters = nnz(complete);
            row.QuarterEnergyError_pct = 100*safeDiv(predicted-measured,measured);
        end
        R = [R;row]; %#ok<AGROW>
    end
end

function D = lossBasis(p,kind,m)
    % Columns multiply the fitted loss slopes. Training inputs lie in [0,m].
    switch kind
        case "linear"
            D = p;
        case "quadratic"
            weight = p.^2/(2*m);
            D = [p-weight,weight];
    end
end

function c = boxLS(D,y)
    % For one or two slopes, enumerate each free / fixed-at-0 / fixed-at-1
    % combination. Solve the free part and retain the best feasible solution.
    n = size(D,2);
    G = D'*D;
    g = D'*y(:);
    best = Inf;
    c = zeros(n,1);
    for k = 0:3^n-1
        state = mod(floor(k./(3.^(0:n-1))),3)';
        free = find(state==0);
        fixed = find(state~=0);
        v = double(state==2);
        if ~isempty(free)
            rhs = g(free);
            if ~isempty(fixed), rhs = rhs-G(free,fixed)*v(fixed); end
            v(free) = G(free,free)\rhs;
        end
        if any(v < -1e-9 | v > 1+1e-9) || any(~isfinite(v)), continue; end
        v = min(1,max(0,v));
        score = v'*G*v-2*g'*v;
        if score < best
            best = score;
            c = v;
        end
    end
end

function c = second(model)
    c = NaN;
    if numel(model.Coefficients)>1, c = model.Coefficients(2); end
end

function R = metrics(model,split,subset,reference,predicted,mask)
    mask = mask & isfinite(reference) & isfinite(predicted);
    a = reference(mask);
    b = predicted(mask);
    e = b-a;
    mae = NaN; rmse = NaN; bias = NaN; r2 = NaN; cor = NaN;
    if ~isempty(e)
        mae = mean(abs(e));
        rmse = sqrt(mean(e.^2));
        bias = mean(e);
        if numel(a)>1 && std(a)>0
            r2 = 1-sum(e.^2)/sum((a-mean(a)).^2);
            if std(b)>0
                C = corrcoef(a,b);
                cor = C(1,2);
            end
        end
    end
    R = table(string(model),string(split),string(subset),nnz(mask),mae,rmse,bias,r2,cor, ...
        'VariableNames',{'Model','Split','Subset','Samples','MAE_W','RMSE_W','Bias_W','R2','Correlation'});
end

function [a,b,h] = pairedIntegral(y,p,dt,mask)
    i = find(mask);
    h = sum(dt(i))/3600;
    if isempty(i)
        a = NaN; b = NaN; return;
    end
    a = sum(dt(i).*(y(i)+y(i+1))/2)/3.6e6;
    b = sum(dt(i).*(p(i)+p(i+1))/2)/3.6e6;
end

function value = safeDiv(a,b)
    value = NaN;
    if isfinite(b) && b~=0, value = a/b; end
end

function Q = aggregateQuarters(t,V,valid,goodStep)
    % Split acceptable native segments at the UTC quarter boundary. Linear
    % interpolation at that point makes the two trapezoids conserve energy.
    s = round(posixtime(t)*1000)/1000;
    base = floor(s(1)/900)*900;
    N = floor((s(end)-base)/900)+1;
    E = zeros(N,size(V,2));
    i = find(goodStep & valid(1:end-1) & valid(2:end));
    a = s(i); b = s(i+1);
    bin = floor((a-base)/900)+1;
    edge = base+bin*900;
    first_s = min(b,edge)-a;
    last_s = (b-a)-first_s;
    crosses = last_s>0;
    va = V(i,:); vb = V(i+1,:);
    vm = va+(vb-va).*(first_s./(b-a));
    coverage = accumarray(bin,first_s,[N 1]) ...
        + accumarray(bin(crosses)+1,last_s(crosses),[N 1]);
    for j = 1:size(V,2)
        E(:,j) = accumarray(bin,first_s.*(va(:,j)+vm(:,j))/2,[N 1]) ...
            + accumarray(bin(crosses)+1,last_s(crosses).*(vm(crosses,j)+vb(crosses,j))/2,[N 1]);
    end
    E = E/3.6e6;
    E(abs(coverage-900)>1e-4,:) = NaN;
    Time = datetime(base+(0:N-1)'*900,'ConvertFrom','posixtime','TimeZone','UTC');
    Q = table(Time,coverage,E(:,1),E(:,2),E(:,3), ...
        'VariableNames',{'Time','Coverage_s','Input_kWh','Output_kWh','ModelNative_kWh'});
end

%% Local functions: chapter results for the shared LaTeX loader
function T = thesisMetrics(t,cfg,model,quality,performance,energy,quarters,quarterSeries,api,apiEnergy,etaYield,sensitivity,candidates,lossAudit)
    % Follow the same eight-column contract as the preprocessing exports.
    % All rows identify this native acquisition; Split and Context distinguish
    % evaluation subsets. Its final millisecond is included in the half-open
    % range. These bounds describe identification, independently of the study year.
    T = table('Size',[0 5],'VariableTypes',{'string','double','string','string','string'}, ...
        'VariableNames',{'Key','Value','Unit','Display','Context'});
    addDate("NativeFirstUTC",t(1));
    addDate("NativeLastUTC",t(end));
    addDate("ValidationStartUTC",cfg.validationStart);
    addDate("TestStartUTC",cfg.testStart);
    add("NativeFirstDayUTC",posixtime(t(1)),"epoch seconds","%.3f",string(t(1),"d MMMM yyyy","en_US"));
    add("NativeLastDayUTC",posixtime(t(end)),"epoch seconds","%.3f",string(t(end),"d MMMM yyyy","en_US"));
    add("NativeMedianSeconds",median(seconds(diff(t))),"s","%g","Median spacing of native timestamps in the identification input");
    addBoundary("ValidationBoundaryUTC",cfg.validationStart);
    addBoundary("TestBoundaryUTC",cfg.testStart);
    add("NativeTimestamps",numel(t),"timestamps","%d","All native timestamps in the input");
    add("NativePairs",sum(quality.Paired),"pairs","%d","Finite PV input and DC output at the same timestamp");
    add("ActiveMinW",cfg.activeMin_W,"W","%g","Minimum active PV input");
    add("StableStepW",cfg.stableStep_W,"W","%g","Maximum absolute change to either neighbour for each signal");
    add("MinStepSeconds",cfg.validStep_s(1),"s","%g","Minimum valid consecutive sample spacing");
    add("MaxStepSeconds",cfg.validStep_s(2),"s","%g","Maximum valid consecutive sample spacing");
    add("FitStableOnly",double(cfg.fitStableOnly),"flag","%d","Stability filter enabled for model fitting");
    add("SelectionTolerancePct",100*cfg.simpleTolerance,"percent","%g","Relative tolerance on best active validation MAE");
    add("FitSamples",model.TrainRows,"samples","%d","Actual number of training pairs used for the selected fit");
    add("FitMaxW",model.PfitMax_W,"W","%.2f","Maximum input power among the fitted samples");
    types = ["linear","quadratic"];
    [found,typeID] = ismember(model.Type,types);
    assert(found,'Unknown selected model family in thesis export.');
    add("SelectedModel",typeID,"model code","%d",model.Type);
    add("LossCoefficientOne",model.Coefficients(1),"W/W","%.6f","First fitted loss slope");
    add("LossCoefficientTwo",second(model),"W/W","%.6f","Second fitted loss slope when present");
    add("FixedLossW",model.FixedLoss_W,"W","%.2f","Selected fixed active loss before capping at available PV input");
    add("FixedLossRetained",double(model.FitFixedLoss),"flag","%d","Selected variant fits a nonnegative fixed term");
    for family = types
        fixed = candidates(candidates.Model==family & candidates.FitFixedLoss,:);
        base = candidates(candidates.Model==family & ~candidates.FitFixedLoss,:);
        if isempty(base) || isempty(fixed), continue; end
        key = upper(extractBefore(family,2))+extractAfter(family,1);
        add(key+"TrialFixedLossW",fixed.FixedLoss_W,"W","%.2f",family+" free nonnegative intercept fit");
        add(key+"NoOffsetMAEW",base.ValidationMAE_W,"W","%.2f",family+" validation MAE without a fixed term");
        add(key+"WithOffsetMAEW",fixed.ValidationMAE_W,"W","%.2f",family+" validation MAE with a fitted fixed term");
    end
    intercepts = candidates(candidates.FitFixedLoss,:);
    add("BothFixedTermsZero",double(height(intercepts)==2 && all(intercepts.FixedLoss_W==0)), ...
        "flag","%d","Both constrained intercept fits reached the zero bound");
    training = lossAudit(lossAudit.Source=="Native fitting pairs",:);
    historical = lossAudit(lossAudit.Source=="Historical quarter-hours",:);
    sameLowBin = training.UpperExclusive_W<=cfg.lowPowerCheck_W ...
        & training.NegativePairs>0 & historical.NegativePairs>0;
    add("NegativeLossInBothSources",double(any(sameLowBin)),"flag","%d", ...
        "Native fit and historical quarter both show output above input in a common low-input band");
    add("FitNegativeLossPairs",sum(training.NegativePairs),"pairs","%d","Output above input among pairs used for fitting");
    add("YieldBenchmarkEfficiencyPct",100*etaYield,"percent","%.3f","Constant yield benchmark fitted on API training quarters");

    for j = 1:height(quality)
        split = quality.Split(j);
        native = performance(performance.Model==model.Type & performance.Split==split ...
            & performance.Subset=="active",:);
        integrated = energy(energy.Model==model.Type & energy.Split==split,:);
        add(split+"ActivePairs",quality.ActivePairs(j),"pairs","%d",split+" active nonnegative pairs");
        add(split+"StableActivePairs",quality.StableActive(j),"pairs","%d",split+" active pairs meeting the stability rule");
        add(split+"NegativeLossPairs",quality.NegativeMeasuredLoss(j),"pairs","%d",split+" finite pairs with output above input");
        add(split+"ActiveMAEW",native.MAE_W,"W","%.2f",split+" active native output mean absolute error");
        add(split+"ActiveRMSEW",native.RMSE_W,"W","%.2f",split+" active native output root mean squared error");
        add(split+"ActiveBiasW",native.Bias_W,"W","%.2f",split+" active native predicted minus measured output");
        add(split+"NativeEnergyErrorPct",integrated.Error_pct,"percent","%.3f", ...
            split+" integrated output error over valid native segments");
    end

    for split = ["Validation","Test"]
        quarter = quarters(quarters.Split==split & quarters.Subset=="Model at mean input",:);
        add(split+"CompleteQuarters",quarter.Samples,"quarters","%d",split+" native quarters with full 900 s coverage");
        add(split+"QuarterMAEW",quarter.MAE_W,"W","%.2f",split+" model at mean input versus integrated measured output");
        for input = ["Input","Yield"]
            method = "ModelFrom"+input+"_W";
            score = api(api.Split==split & api.Subset==method,:);
            total = apiEnergy(apiEnergy.Split==split & apiEnergy.Method==method,:);
            prefix = split+"API"+input;
            add(prefix+"Quarters",score.Samples,"quarters","%d",split+" matched historical API quarters");
            add(prefix+"MAEW",score.MAE_W,"W","%.2f",split+" API "+input+" prediction versus reported DC output");
            add(prefix+"EnergyErrorPct",total.Error_pct,"percent","%.3f",split+" API "+input+" predicted minus measured energy relative to measured");
        end
    end

    aggregation = quarters(quarters.Split=="Test" & quarters.Subset=="Aggregation only",:);
    add("TestAggregationMAEW",aggregation.MAE_W,"W","%.2f", ...
        "Mean absolute difference between the two orders of averaging predicted output on complete test quarters");
    matched = quarterSeries.Test & quarterSeries.Complete & isfinite(quarterSeries.Output_kWh) ...
        & isfinite(quarterSeries.ModelMeanInput_kWh);
    measured_kWh = sum(quarterSeries.Output_kWh(matched));
    predicted_kWh = sum(quarterSeries.ModelMeanInput_kWh(matched));
    add("TestQuarterEnergyErrorPct",100*safeDiv(predicted_kWh-measured_kWh,measured_kWh),"percent","%.3f", ...
        "Model at mean input: predicted minus measured total DC energy relative to measured total on complete test quarters");

    % Each scenario gets numbered keys so the LaTeX table follows the actual
    % configuration, including a different number or order of comparisons.
    R = sensitivity;
    selected = R(R.SelectedSetting,:);
    assert(height(selected)==1 && selected.FitSamples==model.TrainRows, ...
        'Threshold comparison and the model fit must use the same selected training set.');
    % Compare the selected family on the same active validation set after
    % omitting all training pairs below the diagnostic cutoff, irrespective of sign.
    higher = R(R.TrainActiveMin_W==cfg.lowPowerCheck_W & ...
        R.RequireNeighbours==selected.RequireNeighbours & R.StableStep_W==selected.StableStep_W,:);
    scoreFields = {'LinearMAE_W','QuadraticMAE_W'};
    field = scoreFields{find(types==model.Type,1)};
    hasCheck = cfg.lowPowerCheck_W>cfg.activeMin_W && height(higher)==1 ...
        && isfinite(higher.(field)) && isfinite(selected.(field));
    add("HasLowPowerCheck",double(hasCheck),"flag","%d","Same-family validation comparison available");
    if hasCheck
        add("LowPowerCheckW",cfg.lowPowerCheck_W,"W","%g","Input cutoff applied only to training");
        add("FullRangeValMAEW",selected.(field),"W","%.2f","Selected family with standard training");
        add("HigherCutoffValMAEW",higher.(field),"W","%.2f","Same family at the higher training cutoff");
    end
    add("SensRows",height(R),"rows","%d","Threshold comparison scenarios");
    add("SensHighInputMinW",selected.HighInputMin_W,"W","%g","Start of upper fifth of baseline active training inputs");
    add("SensValidationPairs",selected.ValidationActivePairs,"pairs","%d","Common active validation pairs");
    add("SensValidationQuarters",selected.CompleteValidationQuarters,"quarters","%d","Complete quarters used for the threshold energy comparison");
    add("SensSelectedHighPct",selected.RetainedHighInput_pct,"percent","%.1f","Upper-fifth retention at the chosen settings");
    scoresByFamily = R{:,{'LinearMAE_W','QuadraticMAE_W'}};
    scoreKeys = ["Linear","Quadratic"];
    familyNames = ["linear","quadratic"];
    % Compare unrounded scores. Missing fits cannot win. For exact ties the
    % prose names the first attaining row and family; the table marks all ties.
    ranked = scoresByFamily;
    ranked(~isfinite(ranked)) = Inf;
    [minimumByRow,familyByRow] = min(ranked,[],2);
    [minimumMAE,bestRow] = min(minimumByRow);
    assert(isfinite(minimumMAE),'No finite candidate MAE in the threshold comparison.');
    bestFamily = familyByRow(bestRow);
    add("SensBestMAEW",minimumMAE,"W","%.2f","Lowest validation MAE across all candidate families and training settings");
    add("SensBestModel",bestFamily,"model code","%d",familyNames(bestFamily));
    add("SensBestActiveMinW",R.TrainActiveMin_W(bestRow),"W","%g","Minimum PV input at the lowest validation MAE");
    add("SensBestStepW",R.StableStep_W(bestRow),"W","%g","Maximum power change for the best fit when finite");
    add("SensBestNeighbours",double(R.RequireNeighbours(bestRow)),"flag","%d","Best fit required valid neighbouring readings");
    add("SensBestFiniteStep",double(isfinite(R.StableStep_W(bestRow))),"flag","%d","Best fit used a finite maximum change");
    for j = 1:height(R)
        prefix = "SensRow"+string(j);
        for k = 1:numel(scoreKeys)
            mae = scoresByFamily(j,k);
            add(prefix+scoreKeys(k)+"MAEW",mae,"W","%.2f",familyNames(k)+" active validation MAE");
            add(prefix+scoreKeys(k)+"Best",double(mae==minimumMAE),"flag","%d","Attains global minimum before rounding");
        end
        [fitted,typeID] = ismember(R.Model(j),types);
        name = "n/a";
        if fitted, name = familyNames(typeID); end
        add(prefix+"SelectedModel",typeID,"model code","%d",name);
        add(prefix+"ActiveMinW",R.TrainActiveMin_W(j),"W","%g","Minimum PV input for training");
        add(prefix+"Neighbours",double(R.RequireNeighbours(j)),"flag","%d","Valid preceding and following readings required");
        add(prefix+"FiniteStep",double(isfinite(R.StableStep_W(j))),"flag","%d","A finite adjacent-change limit applies");
        add(prefix+"StepW",R.StableStep_W(j),"W","%g","Maximum change to either neighbour when finite");
        add(prefix+"Selected",double(R.SelectedSetting(j)),"flag","%d","Settings used for the main fit");
        add(prefix+"FitSamples",R.FitSamples(j),"samples","%d","Training pairs retained");
        add(prefix+"RetainedPct",R.RetainedActive_pct(j),"percent","%.1f","Share of active training pairs at this minimum input");
        add(prefix+"HighPct",R.RetainedHighInput_pct(j),"percent","%.1f","Share of the common upper-fifth training group retained");
        add(prefix+"MAEW",R.ValidationMAE_W(j),"W","%.2f","MAE on the common active validation pairs");
        add(prefix+"BiasW",R.ValidationBias_W(j),"W","%.2f","Mean signed error on the common active validation pairs");
        add(prefix+"Quarters",R.CompleteValidationQuarters(j),"quarters","%d","Complete quarters within validation data used by the comparison");
        add(prefix+"EnergyPct",R.QuarterEnergyError_pct(j),"percent","%.3f","Relative signed DC energy error over complete validation quarters");
    end

    % Compare changes to the activity limit at the chosen stability setting.
    % The range of validation MAEs uses full precision before display rounding.
    atStep = R.RequireNeighbours==selected.RequireNeighbours & R.StableStep_W==selected.StableStep_W;
    scores = R.ValidationMAE_W(atStep);
    usable = numel(scores)>1 && all(isfinite(scores));
    add("SensActivityCompared",double(usable),"flag","%d","Multiple training input thresholds with finite errors");
    if usable
        add("SensActivityMinW",min(R.TrainActiveMin_W(atStep)),"W","%g","Lowest training input cutoff compared");
        add("SensActivityMaxW",max(R.TrainActiveMin_W(atStep)),"W","%g","Highest training input cutoff compared");
        add("SensActivityMAESpreadW",max(scores)-min(scores),"W","%.2f","Range of validation MAEs when varying training input cutoff");
    end

    % For the prose compare with the next tighter tested step at fixed activity.
    tighter = R(R.TrainActiveMin_W==selected.TrainActiveMin_W & R.RequireNeighbours ...
        & R.StableStep_W<selected.StableStep_W,:);
    [~,ix] = max(tighter.StableStep_W);
    usable = selected.RequireNeighbours && isfinite(selected.StableStep_W) && ~isempty(ix) ...
        && isfinite(tighter.ValidationMAE_W(ix)) && isfinite(selected.ValidationMAE_W);
    add("SensTighterCompared",double(usable),"flag","%d","Chosen and next tighter stability limits have comparable scores");
    if usable
        add("SensTighterStepW",tighter.StableStep_W(ix),"W","%g","Next tighter tested stability limit");
        add("SensTighterHighPct",tighter.RetainedHighInput_pct(ix),"percent","%.1f","Upper-fifth retention with the next tighter limit");
        add("SensDeltaMAEW",selected.ValidationMAE_W-tighter.ValidationMAE_W(ix),"W","%.2f", ...
            "Chosen minus next tighter validation MAE at the configured active minimum");
    end

    assert(numel(unique(T.Key))==height(T),'Duplicate charge-controller thesis key.');
    stamps = [t(1); t(end)+milliseconds(1); datetime('now','TimeZone','UTC')];
    stamps.Format = 'yyyy-MM-dd''T''HH:mm:ss.SSS''Z''';
    T.PeriodStartUTC = repmat(string(stamps(1)),height(T),1);
    T.PeriodEndUTCExclusive = repmat(string(stamps(2)),height(T),1);
    T.GeneratedUTC = repmat(string(stamps(3)),height(T),1);

    function addBoundary(key,stamp)
        stamp.TimeZone = 'UTC';
        fmt = "d MMMM yyyy";
        if stamp~=dateshift(stamp,'start','day'), fmt = fmt+" HH:mm:ss.SSS"; end
        add(key,posixtime(stamp),"epoch seconds","%.3f",string(stamp,fmt,"en_US"));
    end

    function addDate(key,stamp)
        stamp.TimeZone = 'UTC';
        stamp.Format = 'yyyy-MM-dd HH:mm:ss.SSS';
        add(key,posixtime(stamp),"epoch seconds","%.3f",string(stamp));
    end

    function add(key,value,unit,fmt,context)
        assert(isscalar(value),'Expected one value for thesis key %s.',key);
        rendered = "NA";
        if isfinite(value), rendered = string(sprintf(fmt,value)); end
        T(end+1,:) = {key,value,unit,rendered,context};
    end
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
