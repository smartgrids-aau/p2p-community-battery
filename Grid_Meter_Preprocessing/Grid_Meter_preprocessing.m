%% External grid-meter preprocessing
% Purpose      Prepare measured grid import and export for producer load
%              reconstruction and for comparison with the ESS baseline.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Place in Grid_Meter_Preprocessing and run the complete script.
%              Section 1 controls workbook selection, plotting and file export.
% Input        Two directional workbooks in #Data_Input/Grid_Meter. The first
%              sheet has the date and interval energy in columns A and B, with
%              headings on row 3. Select import first and export second.
%              The study-period audit reads Coverage from AC_PV_synchronized.mat.
%              The full archive can also be preprocessed before synchronization.
% Output       grid_meter_results/Grid_Meter_preprocessed.mat contains Grid15
%              for Load_reconstruction. Grid_Meter_Output_Index.csv lists CSVs.
%              ThesisMetrics also feeds thesis_results/Grid_Meter_preprocessing.csv
%              at the project root for the thesis text and grid-meter table.
% Conventions  Local interval-end labels for the original meter format.
%              Convert to UTC before shifting to interval starts. Energy in
%              kWh per quarter, mean power in W, positive net energy = import.
% Quality      Keep both directional readings, including measured zeros.
%              Missing or invalid readings remain NaN. StudyYear counts
%              missing quarters at the archive edges as well as interior gaps.
%              A period total requires every reading in that direction.
% AI support   AI tools assisted with restructuring, documenting quality rules,
%              implementing the study-year audit and the LaTeX results export.
clearvars; clc; close all;

%% 1. Configure the analysis and select source workbooks
cfg.selectFilesAgain = true; % true: open both pickers; false: use the names below

% Automatic selection uses these filenames under #Data_Input/Grid_Meter.
cfg.importName = 'grid_import.xlsx';
cfg.exportName = 'grid_export.xlsx';
cfg.timeZone = 'Europe/Vienna';
cfg.intervalMinutes = 15;
cfg.timestampLabel = 'end'; % 'end' or 'start'

cfg.makePlots = true;  % display the diagnostic figure
cfg.writeFiles = true; % save MAT, CSV and any generated figure
cfg.writeThesisResults = true; % also publish this stage's metrics when writeFiles is true
cfg.thesisResultsFolder = 'thesis_results'; % relative to the project root
scriptFolder = fileparts(mfilename('fullpath'));
assert(~isempty(scriptFolder),'Save the script before running it.');
projectFolder = fileparts(scriptFolder);
cfg.syncResultFile = fullfile(projectFolder,'AC_PV_Preprocessing','ac_pv_results','AC_PV_synchronized.mat');
dataFolder = fullfile(projectFolder,'#Data_Input','Grid_Meter');
if ~isfolder(dataFolder)
    assert(cfg.selectFilesAgain,'Missing grid-meter input folder: %s',dataFolder);
    dataFolder = projectFolder; % starting directory for manual selection
end
outputFolder = fullfile(scriptFolder,'grid_meter_results');
assert(ismember(string(cfg.timestampLabel),["start","end"]),'Invalid timestamp convention.');
assert(cfg.intervalMinutes == 15,'This module expects quarter-hour input.');
cfg.importFile = meterInput(dataFolder,cfg.importName,'IMPORT (grid purchase)',cfg.selectFilesAgain);
cfg.exportFile = meterInput(dataFolder,cfg.exportName,'EXPORT (feed-in)',cfg.selectFilesAgain);
assert(~strcmpi(cfg.importFile,cfg.exportFile),'Select different import and export files.');
fprintf('Import: %s\nExport: %s\n',cfg.importFile,cfg.exportFile);

%% 2. Import directional measurements and normalize timestamps
[ImportRaw,Import15,importAudit] = readMeter(cfg.importFile,cfg);
[ExportRaw,Export15,exportAudit] = readMeter(cfg.exportFile,cfg);
% A full UTC timeline per direction is retained (including export-only history).
SourceAudit = [addvars(importAudit,"Import",'Before',1,'NewVariableNames','Direction'); ...
               addvars(exportAudit,"Export",'Before',1,'NewVariableNames','Direction')];
disp(SourceAudit);

%% 3. Align import and export on the common UTC 15-minute grid
first = max(Import15.Time(1),Export15.Time(1));
last  = min(Import15.Time(end),Export15.Time(end));
assert(first<=last,'The meter files have no common time range.');
Time = (first:minutes(cfg.intervalMinutes):last)';
[okI,ii] = ismember(Time,Import15.Time);
[okE,ie] = ismember(Time,Export15.Time);
assert(all(okI & okE),'Internal timeline error.');
Grid15 = table(Time);
Grid15.grid_import_kWh = Import15.Energy_kWh(ii);
Grid15.grid_export_kWh = Export15.Energy_kWh(ie);
Grid15.ImportSourceRow = Import15.SourceRow(ii);
Grid15.ExportSourceRow = Export15.SourceRow(ie);
Grid15.ImportPresent = Import15.Present(ii);
Grid15.ExportPresent = Export15.Present(ie);
Grid15.ImportValid = Import15.Valid(ii);
Grid15.ExportValid = Export15.Valid(ie);
Grid15.Complete = Grid15.ImportValid & Grid15.ExportValid;
Grid15.grid_net_kWh = Grid15.grid_import_kWh - Grid15.grid_export_kWh;
% Positive net means import. Directional energies remain independent.
scale = 1000/(cfg.intervalMinutes/60);
Grid15.grid_import_W = scale*Grid15.grid_import_kWh;
Grid15.grid_export_W = scale*Grid15.grid_export_kWh;
Grid15.grid_W = scale*Grid15.grid_net_kWh;
Grid15.BothDirections = Grid15.Complete & Grid15.grid_import_kWh>0 & Grid15.grid_export_kWh>0;
Grid15.BothZero = Grid15.Complete & Grid15.grid_import_kWh==0 & Grid15.grid_export_kWh==0;
Unresolved = Grid15(~Grid15.Complete,:);

%% 4. Energy and coverage summaries
% All energy comparisons use common valid support; gaps are not zero.
m = Grid15.Complete;
StartUTC = Time(1); EndUTCExclusive = Time(end)+minutes(cfg.intervalMinutes);
Summary = table(StartUTC,EndUTCExclusive,height(Grid15),nnz(m),nnz(~m), ...
    100*nnz(m)/height(Grid15),sumKnown(Grid15.grid_import_kWh(m)), ...
    sumKnown(Grid15.grid_export_kWh(m)),sumKnown(Grid15.grid_net_kWh(m)), ...
    maxKnown(Grid15.grid_import_W),maxKnown(Grid15.grid_export_W), ...
    nnz(Grid15.BothDirections),nnz(Grid15.BothZero), ...
    'VariableNames',{'StartUTC','EndUTCExclusive','ExpectedBins','CompleteBins', ...
    'UnresolvedBins','Complete_pct','Import_kWh','Export_kWh','Net_kWh', ...
    'PeakImport_W','PeakExport_W','BothDirectionsBins','BothZeroBins'});
Daily = aggregatePeriods(Grid15,'day',cfg);
Monthly = aggregatePeriods(Grid15,'month',cfg);
fprintf('\nCommon range (UTC, end exclusive): %s to %s\n',string(StartUTC),string(EndUTCExclusive));
disp(Summary); disp(Monthly);
if ~all(m), warning('%d common intervals unresolved. Do not use as complete simulation inputs.',nnz(~m)); end

%% 5. Audit the selected synchronization period against the meter archive
% The sync MAT is the machine-readable output, even when CSV export is off.
% Import only its one-row coverage report. The meter archive never determines
% the study boundaries: missing edge readings must count towards unresolved bins.
step = minutes(cfg.intervalMinutes);
hasPeriod = isfile(cfg.syncResultFile);
if hasPeriod
    sync = load(cfg.syncResultFile,'Coverage');
    assert(isfield(sync,'Coverage') && istable(sync.Coverage) && height(sync.Coverage)==1 && ...
        all(ismember({'StartUTC','EndUTCExclusive'},sync.Coverage.Properties.VariableNames)), ...
        'Invalid synchronization Coverage report in %s. Rerun AC_PV_synchronization.m.',cfg.syncResultFile);
    studyStartUTC = sync.Coverage.StartUTC;
    studyEndUTC = sync.Coverage.EndUTCExclusive;
    assert(isdatetime(studyStartUTC) && isdatetime(studyEndUTC) && ...
        strcmp(studyStartUTC.TimeZone,'UTC') && strcmp(studyEndUTC.TimeZone,'UTC') && ...
        studyEndUTC>studyStartUTC && all(mod(posixtime([studyStartUTC;studyEndUTC]),seconds(step))==0), ...
        'Invalid quarter-hour UTC bounds in %s.',cfg.syncResultFile);
    studyTime = (studyStartUTC:step:studyEndUTC-step)';
else
    warning('No synchronized period yet. Preprocessing the full meter archive. Run AC_PV_synchronization.m and rerun this script for the study-period table.');
    studyStartUTC = NaT(1,1,'TimeZone','UTC'); studyEndUTC = studyStartUTC;
    studyTime = NaT(0,1,'TimeZone','UTC');
end
[hasImport,iImport] = ismember(studyTime,Import15.Time);
[hasExport,iExport] = ismember(studyTime,Export15.Time);
importOK = false(size(studyTime)); exportOK = false(size(studyTime));
importOK(hasImport) = Import15.Valid(iImport(hasImport));
exportOK(hasExport) = Export15.Valid(iExport(hasExport));
bothOK = importOK & exportOK;
nExpected = numel(studyTime);
StudyYear = table(studyStartUTC,studyEndUTC,nExpected,nnz(importOK),nnz(exportOK), ...
    nnz(bothOK),nnz(~bothOK),100*nnz(bothOK)/nExpected, ...
    sumKnown(Import15.Energy_kWh(iImport(bothOK))), ...
    sumKnown(Export15.Energy_kWh(iExport(bothOK))), ...
    'VariableNames',{'StartUTC','EndUTCExclusive','ExpectedBins','ValidImportBins', ...
    'ValidExportBins','CompleteBins','UnresolvedBins','Complete_pct', ...
    'ImportOnCompleteBins_kWh','ExportOnCompleteBins_kWh'});
% Report each directional total only if that direction covers the whole period.
StudyYear.ImportPeriod_kWh = NaN;
StudyYear.ExportPeriod_kWh = NaN;
if hasPeriod && all(importOK), StudyYear.ImportPeriod_kWh = sum(Import15.Energy_kWh(iImport)); end
if hasPeriod && all(exportOK), StudyYear.ExportPeriod_kWh = sum(Export15.Energy_kWh(iExport)); end
localBounds = [studyStartUTC; studyEndUTC]; localBounds.TimeZone = cfg.timeZone;
StudyYear.StartLocal = localBounds(1);
StudyYear.EndLocalExclusive = localBounds(2);
StudyYear.LastDayLocal = localBounds(2); % NaT until a synchronized period exists
if hasPeriod, StudyYear.LastDayLocal = dateshift(localBounds(2)-step,'start','day'); end
% Retain the former annual fields for downstream readers of the MAT file.
StudyYear.ImportFullYear_kWh = NaN;
StudyYear.ExportFullYear_kWh = NaN;
if hasPeriod && localBounds(1)+calyears(1)==localBounds(2)
    StudyYear.ImportFullYear_kWh = StudyYear.ImportPeriod_kWh;
    StudyYear.ExportFullYear_kWh = StudyYear.ExportPeriod_kWh;
end
if ~hasPeriod
    counts={'ExpectedBins','ValidImportBins','ValidExportBins','CompleteBins','UnresolvedBins'};
    StudyYear{1,counts}=nan(1,numel(counts));
end
ThesisMetrics = gridThesisMetrics(StudyYear);
disp(StudyYear);
% Consecutive gaps are easier to inspect than a long list of individual rows.
edges = diff([false; ~bothOK; false]);
a = find(edges==1); b = find(edges==-1)-1;
StudyGaps = table(studyTime(a),studyTime(b)+step,b-a+1, ...
    'VariableNames',{'StartUTC','EndUTCExclusive','UnresolvedBins'});
StudyGaps.InvalidOrMissingImportBins = zeros(height(StudyGaps),1);
StudyGaps.InvalidOrMissingExportBins = zeros(height(StudyGaps),1);
for k = 1:height(StudyGaps)
    rows = a(k):b(k);
    StudyGaps.InvalidOrMissingImportBins(k) = nnz(~importOK(rows));
    StudyGaps.InvalidOrMissingExportBins(k) = nnz(~exportOK(rows));
end
assert(~hasPeriod || sum(StudyGaps.UnresolvedBins)==StudyYear.UnresolvedBins,'Study gap count mismatch.');
if ~isempty(StudyGaps)
    warning('Study period contains %d incomplete quarters. See Grid_Meter_StudyGaps.csv.',nnz(~bothOK));
end

%% 6. Diagnostic plots
if cfg.makePlots
    f = figure('Name','External grid meter','Color','w','Units','pixels','Position',[40 40 1600 900]);
    tl = tiledlayout(f,3,1,'TileSpacing','compact','Padding','compact');
    title(tl,'Grid-Meter: measured import and export');
    nexttile;
    plot(Grid15.Time,Grid15.grid_import_W/1000); hold on;
    plot(Grid15.Time,-Grid15.grid_export_W/1000); yline(0,':'); grid on;
    ylabel('Mean power [kW]'); legend('Import','Export (negative)','Location','best');
    nexttile;
    plot(Daily.PeriodStartLocal,Daily.Import_kWh); hold on;
    plot(Daily.PeriodStartLocal,Daily.Export_kWh); grid on;
    ylabel('Energy [kWh/day]'); legend('Import','Export','Location','best');
    title('Daily totals on common valid support (boundary days may be partial)');
    nexttile;
    bar(Monthly.PeriodStartLocal,[Monthly.Import_kWh,-Monthly.Export_kWh],'grouped'); grid on;
    ylabel('Energy [kWh/month]'); legend('Import','Export (negative)','Location','best');
    title('Monthly totals (see coverage report for partial months)');
    set(findall(f,'Type','legend'),'FontSize',9);
end

%% 7. Export MAT, CSV and diagnostic figures
% The MAT file is the canonical machine-readable result. UTC timestamps,
% directional energy and quality flags are preserved in exported CSVs.
metadata = struct('version','2026-12','timeConvention','UTC interval start', ...
    'signConvention','positive grid net = import','intervalMinutes',cfg.intervalMinutes, ...
    'studyPeriodSource',cfg.syncResultFile,'sourceTimeZone',cfg.timeZone,'sourceTimestampLabel',cfg.timestampLabel, ...
    'missingPolicy','NaN, never zero-filled','sourceImport',cfg.importFile, ...
    'sourceExport',cfg.exportFile,'DSTPolicy','Repeated local timestamps mapped in source row order; unmatched ambiguous rows rejected');
ImportRejected = ImportRaw(~ImportRaw.Mapped | ~ImportRaw.ValidEnergy,:);
ExportRejected = ExportRaw(~ExportRaw.Mapped | ~ExportRaw.ValidEnergy,:);
tables = {Grid15; SourceAudit; Summary; Daily; Monthly; Unresolved; ...
    ImportRejected; ExportRejected; StudyYear; StudyGaps; ThesisMetrics};
variables = ["Grid15";"SourceAudit";"Summary";"Daily";"Monthly";"Unresolved"; ...
    "ImportRejected";"ExportRejected";"StudyYear";"StudyGaps";"ThesisMetrics"];
files = "Grid_Meter_" + variables + ".csv";
files(1) = "Grid_Meter_15min.csv";
OutputIndex = table(files,variables,cellfun(@height,tables), ...
    'VariableNames',{'File','MATVariable','Rows'});
if cfg.writeFiles
    if ~isfolder(outputFolder), mkdir(outputFolder); end
    save(fullfile(outputFolder,'Grid_Meter_preprocessed.mat'),'Grid15','Import15','Export15', ...
        'ImportRaw','ExportRaw','SourceAudit','Summary','Daily','Monthly','Unresolved','metadata','cfg', ...
        'ImportRejected','ExportRejected','StudyYear','StudyGaps','ThesisMetrics','OutputIndex','-v7');
    for k=1:numel(tables)
        writeUTC(tables{k},fullfile(outputFolder,files(k)));
    end
    writetable(OutputIndex,fullfile(outputFolder,'Grid_Meter_Output_Index.csv'));
    if cfg.makePlots
        savefig(f,fullfile(outputFolder,'Grid_Meter_overview.fig'));
        exportgraphics(f,fullfile(outputFolder,'Grid_Meter_overview.png'),'Resolution',200);
    end
    if cfg.writeThesisResults
        publishGridThesisMetrics(ThesisMetrics,fullfile(projectFolder,cfg.thesisResultsFolder));
    end
    fprintf('Results saved in %s\n',outputFolder);
end

%% Local functions
function file=meterInput(root,name,direction,manual)
    file=fullfile(root,name);
    if ~manual && isfile(file),return;end
    assert(usejava('desktop'),'Missing or manually requested %s workbook. Check the configured filename: %s',direction,file);
    [selected,folder]=uigetfile({'*.xlsx;*.xls','Meter workbooks (*.xlsx, *.xls)'}, ...
        ['Select ' direction ' workbook'],fullfile(root,name));
    assert(~isequal(selected,0),'Meter input selection cancelled.');
    file=fullfile(folder,selected);
end

function [Raw,T,A] = readMeter(file,cfg)
    C = readcell(file,'Sheet',1,'UseExcel',false);
    assert(size(C,1)>=4 && size(C,2)>=2,'Expected two columns and three header rows: %s',file);
    assert(strcmpi(strtrim(string(C{3,1})),"Datum") && ...
        contains(lower(string(C{3,2})),"kwh"),'Unexpected header in %s',file);
    % Do not include the metering point identifier in the result tables.
    rawCells = C(4:end,1:2); n = size(rawCells,1);
    wall = NaT(n,1); EnergyRaw_kWh = nan(n,1);
    % Vectorized import of the actual text timestamps and numeric energy.
    isText = @(x) ischar(x) || (isstring(x) && isscalar(x));
    isNum = @(x) isnumeric(x) && isscalar(x);
    x = rawCells(:,1); y = rawCells(:,2);
    textRows = find(cellfun(isText,x));
    if ~isempty(textRows)
        try
            wall(textRows)=datetime(strtrim(string(x(textRows))),'InputFormat','dd.MM.yyyy HH:mm');
        catch
            % Isolate malformed timestamps rather than discarding good rows.
            for k=textRows(:)'
                try, wall(k)=datetime(strtrim(string(x{k})),'InputFormat','dd.MM.yyyy HH:mm'); catch, end
            end
        end
    end
    numericRows=find(cellfun(isNum,x));
    if ~isempty(numericRows)
        values=cell2mat(x(numericRows)); good=isfinite(values);
        wall(numericRows(good))=datetime(values(good),'ConvertFrom','excel');
    end
    dateRows=find(cellfun(@(v) isdatetime(v) && isscalar(v),x));
    for k=dateRows(:)'
        d=x{k}; d.TimeZone=''; wall(k)=d;
    end
    numericRows=find(cellfun(isNum,y));
    EnergyRaw_kWh(numericRows)=cell2mat(y(numericRows));
    textRows=find(cellfun(isText,y));
    EnergyRaw_kWh(textRows)=str2double(strrep(strtrim(string(y(textRows))),',','.'));
    SourceRow = (4:n+3)';
    ValidEnergy = isfinite(EnergyRaw_kWh) & EnergyRaw_kWh>=0;
    validWall = ~isnat(wall) & mod(minute(wall),cfg.intervalMinutes)==0 & second(wall)==0;
    assert(any(validWall),'No valid quarter-hour timestamps: %s',file);
    % Enumerate candidate UTC timestamps, then map their local wall clocks.
    % No manual +1/+2 offset assumptions, and no loss of repeated fall hour.
    lo = dateshift(min(wall(validWall)),'start','day')-days(2); lo.TimeZone='UTC';
    hi = dateshift(max(wall(validWall)),'start','day')+days(2); hi.TimeZone='UTC';
    candidates = (lo:minutes(cfg.intervalMinutes):hi)';
    local = candidates; local.TimeZone=cfg.timeZone; local.TimeZone='';
    [keys,firstIdx] = unique(local,'first'); [~,lastIdx] = unique(local,'last');
    [found,loc] = ismember(wall,keys); found = found & validWall;
    Time = NaT(n,1,'TimeZone','UTC'); Mapped = false(n,1);
    DSTRepeated = false(n,1); MappingStatus = repmat("InvalidTimestamp",n,1);
    MappingStatus(validWall & ~found) = "NonexistentLocalTime";
    idx = find(found);
    counts = accumarray(loc(idx),1,[numel(keys),1]);
    ambiguous = firstIdx~=lastIdx;
    DSTRepeated(idx)=ambiguous(loc(idx));
    % Map the usual unambiguous rows in one vectorized operation.
    regular = idx(~ambiguous(loc(idx)) & counts(loc(idx))==1);
    Time(regular)=candidates(firstIdx(loc(regular)));
    Mapped(regular)=true; MappingStatus(regular)="Mapped";
    duplicate = idx(~ambiguous(loc(idx)) & counts(loc(idx))>1);
    MappingStatus(duplicate)="DuplicateLocalTimestamp";
    % Only the handful of repeated fall-hour labels require individual mapping.
    for key=find(ambiguous & counts>0)'
        rows=find(found & loc==key); % original file order
        if numel(rows)==2
            Time(rows)=candidates([firstIdx(key);lastIdx(key)]);
            Mapped(rows)=true; MappingStatus(rows)="MappedDSTPair";
        else
            MappingStatus(rows)="UnresolvedDST";
        end
    end
    assert(any(Mapped),'No uniquely mappable timestamps: %s',file);
    assert(all(diff(Time(Mapped))>seconds(0)), ...
        'Source rows are not chronological after DST mapping. Check the original file order: %s',file);
    if strcmp(cfg.timestampLabel,'end'), Time=Time-minutes(cfg.intervalMinutes); end
    LocalLabel = wall; LocalLabel.Format='dd.MM.yyyy HH:mm';
    Raw=table(SourceRow,LocalLabel,Time,EnergyRaw_kWh,ValidEnergy,Mapped,DSTRepeated,MappingStatus);
    grid=(min(Time(Mapped)):minutes(cfg.intervalMinutes):max(Time(Mapped)))';
    [present,ix]=ismember(grid,Time(Mapped)); rawIndex=find(Mapped); rawIndex=rawIndex(ix(present));
    Energy_kWh=nan(size(grid)); SourceRow=nan(size(grid)); Valid=false(size(grid));
    SourceRow(present)=Raw.SourceRow(rawIndex); Valid(present)=ValidEnergy(rawIndex);
    Energy_kWh(present)=EnergyRaw_kWh(rawIndex); Energy_kWh(~Valid)=NaN;
    T=table(grid,Energy_kWh,SourceRow,present,Valid,'VariableNames',{'Time','Energy_kWh','SourceRow','Present','Valid'});
    A=table(string(file),n,nnz(Mapped),nnz(~Mapped),nnz(~ValidEnergy),nnz(DSTRepeated & Mapped), ...
        grid(1),grid(end)+minutes(cfg.intervalMinutes),height(T),nnz(~present),nnz(~Valid), ...
        nnz(Energy_kWh==0),sumKnown(Energy_kWh),maxKnown(Energy_kWh)*1000/(cfg.intervalMinutes/60), ...
        'VariableNames',{'File','RawRows','MappedRows','RejectedTimestamps','InvalidEnergyRows','DSTRepeatedRows', ...
        'StartUTC','EndUTCExclusive','ExpectedBins','AbsentBins','UnresolvedBins','ZeroBins','Energy_kWh','Peak_W'});
    if nnz(~Mapped)>0 || nnz(~Valid)>0, warning('Unresolved raw rows or timeline gaps in %s; inspect reports.',file); end
end

function T = aggregatePeriods(G,unit,cfg)
    local=G.Time; local.TimeZone=cfg.timeZone;
    period=dateshift(local,'start',unit);
    [PeriodStartLocal,~,g]=unique(period);
    if strcmp(unit,'day'), finish=PeriodStartLocal+caldays(1); else, finish=PeriodStartLocal+calmonths(1); end
    ExpectedBins=round(minutes(finish-PeriodStartLocal)/cfg.intervalMinutes);
    n=numel(PeriodStartLocal); AvailableBins=zeros(n,1); CompleteBins=AvailableBins;
    Import_kWh=nan(n,1); Export_kWh=Import_kWh; Net_kWh=Import_kWh;
    for i=1:n
        mask=g==i; AvailableBins(i)=nnz(mask); mask=mask & G.Complete; CompleteBins(i)=nnz(mask);
        Import_kWh(i)=sumKnown(G.grid_import_kWh(mask)); Export_kWh(i)=sumKnown(G.grid_export_kWh(mask));
        Net_kWh(i)=Import_kWh(i)-Export_kWh(i);
    end
    Coverage_pct=100*CompleteBins./ExpectedBins; FullPeriod=CompleteBins==ExpectedBins;
    T=table(PeriodStartLocal,ExpectedBins,AvailableBins,CompleteBins,Coverage_pct,FullPeriod,Import_kWh,Export_kWh,Net_kWh);
end
function x=sumKnown(v)
    v=v(isfinite(v)); if isempty(v), x=NaN; else, x=sum(v); end
end
function x=maxKnown(v)
    v=v(isfinite(v)); if isempty(v), x=NaN; else, x=max(v); end
end
function writeUTC(T,file)
    % Explicit timezone formatting for interchange; retain local period dates.
    for i=1:width(T)
        name=T.Properties.VariableNames{i};
        if isdatetime(T.(name))
            v=T.(name);
            if strcmp(v.TimeZone,'UTC'), v.Format='yyyy-MM-dd''T''HH:mm:ss''Z''';
            elseif ~isempty(v.TimeZone), v.Format='yyyy-MM-dd HH:mm:ss XXX'; end
            T.(name)=string(v);
        end
    end
    writetable(T,file);
end

function T=gridThesisMetrics(Y)
    % Keep the same CSV columns as the AC-PV stage. Value holds the unrounded
    % number; Display is used by \ThesisValue and Context by \ThesisContext.
    Key=["ExpectedQuarters";"CompleteQuarters";"UnresolvedQuarters"; ...
        "ImportMWh";"ExportMWh";"ImportOnCompleteQuartersMWh";"ExportOnCompleteQuartersMWh"];
    Value=[Y.ExpectedBins;Y.CompleteBins;Y.UnresolvedBins; ...
        Y.ImportPeriod_kWh/1000;Y.ExportPeriod_kWh/1000; ...
        Y.ImportOnCompleteBins_kWh/1000;Y.ExportOnCompleteBins_kWh/1000];
    Unit=["quarters";"quarters";"quarters";"MWh";"MWh";"MWh";"MWh"];
    Display=[compose("%.0f",Value(1:3));compose("%.2f",Value(4:end))];
    Display(~isfinite(Value))="NA";
    Context=["Expected quarters over the synchronization period";"Both directions valid"; ...
        "Import or export missing or invalid";"Whole synchronization period / import"; ...
        "Whole synchronization period / export";"Import on quarters with both readings"; ...
        "Export on quarters with both readings"];
    T=table(Key,Value,Unit,Display,Context);

    % The repeated UTC bounds identify the support of these measurements.
    % All displayable study dates come from the AC-PV synchronization export.
    utcFormat="yyyy-MM-dd'T'HH:mm:ss'Z'";
    startText="NA"; endText="NA";
    if ~isnat(Y.StartUTC)
        startText=string(Y.StartUTC,utcFormat); endText=string(Y.EndUTCExclusive,utcFormat);
    end
    T.PeriodStartUTC=repmat(startText,height(T),1);
    T.PeriodEndUTCExclusive=repmat(endText,height(T),1);
    T.GeneratedUTC=repmat(string(datetime('now','TimeZone','UTC'),utcFormat),height(T),1);
end

function publishGridThesisMetrics(T,folder)
    % Publish only this stage's CSV. A failed write never leaves a half-written
    % CSV at the filename used in Overleaf.
    if ~isfolder(folder), mkdir(folder); end
    dest=fullfile(folder,'Grid_Meter_preprocessing.csv');
    tmp=[tempname(folder) '.csv'];
    cleanup=onCleanup(@() removeTemporaryFile(tmp)); %#ok<NASGU>
    writetable(T,tmp,'Encoding','UTF-8','QuoteStrings',false);
    [ok,message]=movefile(tmp,dest,'f');
    assert(ok,'Could not publish thesis results to %s: %s',dest,message);
    fprintf('Thesis results (%d metrics): %s\n',height(T),dest);
end

function removeTemporaryFile(path)
    if isfile(path), delete(path); end
end
