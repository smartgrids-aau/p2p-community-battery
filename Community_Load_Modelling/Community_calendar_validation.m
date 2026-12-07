%% Calendar alignment of neighbour profiles with the producer study year
% Purpose      Map and check the published household, heat-pump and home-charging profiles
%              before drawing communities.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (V6)
%
% Run          Place beside Community_calendar_mapping.m in Community_Load_Modelling. Run
%              after Neighbour_profile_preprocessing.m and ESS_simulation.m.
% Input        The three profile MAT files in community_load_results/libraries and
%              ESS_Simulation/ess_results/ESS_simulation_results.mat.
% Output       community_load_results/calendar/Community_calendar_maps.mat, diagnostic CSVs
%              and figures. thesis_results/Community_calendar_validation.csv supplies
%              Chapter 5 values (dataset CommunityCalendar).
% Conventions  UTC interval starts and kWh per quarter-hour. Compare source-year and
%              study-year totals using local calendar months. Retain the mapped energy.
% Quality      Check timestamp continuity, the power-to-energy conversion and changes in
%              annual energy caused by repeated or omitted source days.
% Sources      Schlemminger et al., WPuQ v2.0, doi:10.5281/zenodo.5642902.
%              Surmann et al., CINES-REC-CITY, doi:10.24406/fordatis/408.
% AI support   AI tools assisted with restructuring, documentation and verification.
clearvars; clc; close all;

%% 1. Configuration and paths
cfg.localTimeZone = 'Europe/Vienna';
cfg.makePlots = true;
cfg.savePlots = true;
cfg.writeCSV = true;
cfg.writeThesisResults = true;
moduleFolder = fileparts(mfilename('fullpath'));
assert(~isempty(moduleFolder),'Save this script before running it.');
addpath(moduleFolder);
project = fileparts(moduleFolder);
inputFolder = fullfile(moduleFolder,'community_load_results','libraries');
outputFolder = fullfile(moduleFolder,'community_load_results','calendar');
if ~isfolder(outputFolder), mkdir(outputFolder); end
essFile = fullfile(project,'ESS_Simulation','ess_results', ...
    'ESS_simulation_results.mat');
assert(isfile(essFile),'Run ESS_simulation first.');
S = load(essFile,'ESS15','cfg');
Time = S.ESS15.Time(:);
annualStart = S.cfg.annualStartUTC;
annualEnd = S.cfg.annualEndUTCExclusive;
annual = Time>=annualStart & Time<annualEnd;
assert(issorted(Time) && all(seconds(diff(Time))==900) && ~isempty(Time.TimeZone), ...
    'ESS timestamps must form a continuous quarter-hour grid.');
expectedAnnual = seconds(annualEnd-annualStart)/900;
assert(annualEnd==annualStart+calyears(1) && expectedAnnual>0 && nnz(annual)==expectedAnnual,'ESS annual slice is incomplete.');
clear S
fprintf('Target intervals: %d; annual slice: %d\n',numel(Time),nnz(annual));

%% 2. Map each distinct source grid and audit individual profiles
names = ["Household","HeatPump","ElectricVehicle"];
Maps = struct('SourceTime',{},'SourceIndex',{},'DailyAudit',{});
ProfileAudit = table;
MonthlyEnergy = table;
for name = names
    file = fullfile(inputFolder,name+"_profiles.mat");
    assert(isfile(file),'Missing library: %s',char(file));
    S = load(file,'Profiles');
    for k = 1:numel(S.Profiles)
        p = S.Profiles(k);
        m = p.Metadata;
        t = p.Time(:);
        E = p.Energy_kWh(:);
        P = p.Power_W(:);
        assert(numel(t)==numel(E) && numel(t)==numel(P), ...
            'Profile array size mismatch: %s',m.ProfileID);
        assert(all(isfinite(E) & E>=0) && all(isfinite(P) & P>=0), ...
            'Invalid energy or power: %s',m.ProfileID);
        assert(max(abs(E-P/4000))<1e-8,'Invalid power/energy conversion.');
        mapID = 0;
        for j = 1:numel(Maps)
            if isequal(t,Maps(j).SourceTime), mapID = j; break; end
        end
        if mapID==0
            [idx,d] = Community_calendar_mapping(t,Time,cfg.localTimeZone);
            mapID = numel(Maps)+1;
            Maps(mapID).SourceTime = t;
            Maps(mapID).SourceIndex = idx;
            Maps(mapID).DailyAudit = d;
        end
        idx = Maps(mapID).SourceIndex;
        mapped = E(idx);
        original = sum(E);
        mappedAnnual = sum(mapped(annual));
        delta = mappedAnnual-original;
        pct = NaN;
        if original>0, pct = 100*delta/original; end
        row = table(string(m.ProfileID),string(m.Dataset),name, ...
            m.SourceYear,mapID,original,sum(mapped),mappedAnnual, ...
            delta,pct,max(P)/1000,max(P(idx(annual)))/1000, ...
            'VariableNames',{'ProfileID','Dataset','Technology', ...
            'SourceYear','MapID','SourceAnnual_kWh','MappedFull_kWh', ...
            'MappedAnnual_kWh','AnnualDifference_kWh', ...
            'AnnualDifference_pct','SourcePeak_kW','MappedAnnualPeak_kW'});
        ProfileAudit = [ProfileAudit;row]; %#ok<AGROW>
        % Compare seasonal totals by local month (one annual ESS slice).
        a = t; a.TimeZone = cfg.localTimeZone;
        b = Time; b.TimeZone = cfg.localTimeZone;
        for monthID = 1:12
            row = table(string(m.ProfileID),name,string(m.Dataset), ...
                m.SourceYear,monthID,sum(E(month(a)==monthID)), ...
                sum(mapped(annual & month(b)==monthID)), ...
                'VariableNames',{'ProfileID','Technology','Dataset', ...
                'SourceYear','Month','Source_kWh','MappedAnnual_kWh'});
            MonthlyEnergy = [MonthlyEnergy;row]; %#ok<AGROW>
        end
    end
    fprintf('Validated %s: %d profiles\n',name,numel(S.Profiles));
end
assert(numel(unique(ProfileAudit.ProfileID))==height(ProfileAudit), ...
    'Duplicate profile IDs across libraries.');

%% 3. Calendar and energy summaries
MapSummary = table;
DailyAudit = table;
for j = 1:numel(Maps)
    d = Maps(j).DailyAudit;
    d.MapID = repmat(j,height(d),1);
    DailyAudit = [DailyAudit;d]; %#ok<AGROW>
    idx = Maps(j).SourceIndex;
    sourceAnnualIdx = idx(annual);
    src = Maps(j).SourceTime;
    row = table(j,src(1),src(end)+minutes(15), ...
        nnz(ProfileAudit.MapID==j),max(abs(d.SeasonOffset_days)), ...
        nnz(d.ExpectedIntervals==92),nnz(d.ExpectedIntervals==100), ...
        nnz(isfinite(d.SourceDayAdvance_days) & d.SourceDayAdvance_days~=1), ...
        numel(sourceAnnualIdx)-numel(unique(sourceAnnualIdx)), ...
        numel(src)-numel(unique(sourceAnnualIdx)), ...
        'VariableNames',{'MapID','SourceStartUTC','SourceEndUTCExclusive', ...
        'Profiles','MaxSeasonOffset_days','SpringDays','AutumnDays', ...
        'NonconsecutiveDayTransitions','RepeatedAnnualIntervals', ...
        'UnusedSourceIntervals'});
    MapSummary = [MapSummary;row]; %#ok<AGROW>
end
Summary = table;
for name = names
    z = ProfileAudit.Technology==name;
    pct = ProfileAudit.AnnualDifference_pct(z);
    row = table(name,nnz(z),mean(ProfileAudit.SourceAnnual_kWh(z)), ...
        mean(ProfileAudit.MappedAnnual_kWh(z)),mean(pct,'omitnan'), ...
        mean(abs(pct),'omitnan'),max(abs(pct),[],'omitnan'), ...
        'VariableNames',{'Technology','Profiles','MeanSource_kWh', ...
        'MeanMapped_kWh','MeanDifference_pct','MeanAbsDifference_pct', ...
        'MaxAbsDifference_pct'});
    Summary = [Summary;row]; %#ok<AGROW>
end
disp(MapSummary); disp(Summary);
metadata.Method = "Nearest seasonal local weekday; matching DST day type";
metadata.EnergyScaling = false;
metadata.AnnualStartUTC = annualStart;
metadata.AnnualEndUTCExclusive = annualEnd;
metadata.Warning = "Repeated or omitted source days can change annual energy.";
tmpMAT = [tempname(outputFolder) '.mat'];
try
    save(tmpMAT, ...
        'Maps','Time','ProfileAudit','MapSummary','DailyAudit', ...
        'MonthlyEnergy','Summary','metadata','cfg','-v7');
    movefile(tmpMAT,fullfile(outputFolder,'Community_calendar_maps.mat'),'f');
catch err
    if isfile(tmpMAT), delete(tmpMAT); end
    rethrow(err);
end
if cfg.writeCSV
    writetable(MapSummary,fullfile(outputFolder,'Calendar_MapSummary.csv'));
    writetable(DailyAudit,fullfile(outputFolder,'Calendar_DailyAudit.csv'));
    writetable(ProfileAudit,fullfile(outputFolder,'Calendar_ProfileAudit.csv'));
    writetable(Summary,fullfile(outputFolder,'Calendar_Summary.csv'));
    writetable(MonthlyEnergy,fullfile(outputFolder,'Calendar_MonthlyEnergy.csv'));
end

%% 3.1 Export the calendar results for LaTeX
if cfg.writeThesisResults
    keys = ["StudyQuarters";"Profiles";"CalendarMaps";"MaxSeasonOffsetDays"];
    values = [nnz(annual);height(ProfileAudit);numel(Maps);max(MapSummary.MaxSeasonOffset_days)];
    units = ["intervals";"profiles";"maps";"days"];
    contexts = ["Producer study year";"Audited source profiles";"Distinct source grids";"Largest absolute seasonal shift"];
    for j = 1:height(Summary)
        prefix = Summary.Technology(j);
        keys = [keys;prefix+"Profiles";prefix+"MeanAbsEnergyChangePct"]; %#ok<AGROW>
        values = [values;Summary.Profiles(j);Summary.MeanAbsDifference_pct(j)]; %#ok<AGROW>
        units = [units;"profiles";"percent"]; %#ok<AGROW>
        contexts = [contexts;prefix;prefix]; %#ok<AGROW>
    end
    writeThesisResults(project,'Community_calendar_validation.csv', ...
        keys,values,units,contexts,annualStart,annualEnd);
end

%% 4. Diagnostic figures
if cfg.makePlots
    fig = figure('Name','Calendar | Seasonal offset','Color','w');
    hold on; labels = cell(numel(Maps),1);
    for j = 1:numel(Maps)
        d = Maps(j).DailyAudit;
        plot(d.TargetDate,d.SeasonOffset_days,'.-');
        labels{j} = sprintf('Map %d',j);
    end
    grid on; ylabel('Seasonal offset [days]'); xlabel('Target date');
    title('Calendar mapping seasonal displacement');
    legend(labels,'Location','best');
    saveFigure(fig,outputFolder,'Calendar_season_offset',cfg);

    fig = figure('Name','Calendar | Annual energy deviation','Color','w');
    hold on;
    for j = 1:numel(names)
        z = ProfileAudit.Technology==names(j);
        histogram(ProfileAudit.AnnualDifference_pct(z), ...
            'Normalization','probability','FaceAlpha',0.4);
    end
    grid on; xlabel('Mapped annual energy difference [%]');
    ylabel('Relative frequency'); title('Calendar mapping energy impact');
    legend(cellstr(names),'Location','best');
    saveFigure(fig,outputFolder,'Calendar_annual_energy',cfg);

    fig = figure('Name','Calendar | Monthly energy','Color','w');
    tiledlayout(numel(names),1);
    for j = 1:numel(names)
        nexttile; z = MonthlyEnergy.Technology==names(j);
        M = MonthlyEnergy(z,:);
        a = accumarray(M.Month,M.Source_kWh,[12 1],@mean);
        b = accumarray(M.Month,M.MappedAnnual_kWh,[12 1],@mean);
        plot(1:12,a,'o-',1:12,b,'s-'); grid on;
        xlim([1 12]); xticks(1:12); ylabel('Energy [kWh]');
        title(names(j)); legend({'Source','Mapped'},'Location','best');
    end
    xlabel('Local month');
    saveFigure(fig,outputFolder,'Calendar_monthly_energy',cfg);
end
fprintf('\nResults saved in %s\n',outputFolder);

function saveFigure(fig,folder,name,cfg)
if cfg.savePlots
    savefig(fig,fullfile(folder,[name '.fig']));
    exportgraphics(fig,fullfile(folder,[name '.png']),'Resolution',150);
end
end

function writeThesisResults(project,filename,Key,Value,Unit,Context,first,last)
    folder = fullfile(project,'thesis_results');
    if ~isfolder(folder), mkdir(folder); end
    first.TimeZone = 'UTC'; last.TimeZone = 'UTC';
    first.Format = "yyyy-MM-dd'T'HH:mm:ss'Z'"; last.Format = first.Format;
    n = numel(Key);
    assert(numel(unique(Key))==n,'Duplicate thesis result key in %s.',filename);
    Display = compose('%.3f',Value);
    Display = string(regexprep(regexprep(Display,'0+$',''),'\.$',''));
    Display(~isfinite(Value)) = "NA";
    PeriodStartUTC = repmat(string(first),n,1);
    PeriodEndUTCExclusive = repmat(string(last),n,1);
    GeneratedUTC = repmat(string(datetime('now','TimeZone','UTC','Format',first.Format)),n,1);
    T = table(Key,Value,Unit,Display,Context,PeriodStartUTC,PeriodEndUTCExclusive,GeneratedUTC);
    tmp = [tempname(folder) '.csv'];
    try
        writetable(T,tmp,'Encoding','UTF-8');
        movefile(tmp,fullfile(folder,filename),'f');
    catch err
        if isfile(tmp), delete(tmp); end
        rethrow(err);
    end
end
