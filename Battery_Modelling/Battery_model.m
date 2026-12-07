function [E_next_kWh, Pactual_W, Eloss_kWh, info] = Battery_model(E_kWh, Prequest_W, dt_h, model)
% Battery DC-terminal energy model
% Purpose      Advance the internal energy state by one simulation interval.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Call Battery_model(E_kWh,Prequest_W,dt_h,SelectedModel).
% Input        Internal energy in kWh, signed terminal power request in W,
%              interval duration in hours and the parameters produced by
%              Battery_model_identification.m. For a sizing scenario, copy
%              SelectedModel and set its capacity and operating limits.
% Output       Next internal energy, accepted terminal power, loss in kWh
%              and a diagnostic structure. The caller balances any remainder.
% Conventions  Positive terminal power charges the battery. The model accepts
%              one signed request per step. Internal energy changes by
%              etaCharge * charged energy - discharged energy / etaDischarge.
% Quality      Enforce power and energy limits and check conservation. A new
%              reserve limits subsequent discharge without raising stored energy.
%              The fitted efficiencies account for effective battery losses.
%              Converter and external DC auxiliary losses belong to other stages.
% AI support   AI tools assisted with restructuring and documenting the model.

%% 1. Check the state, parameters and operating limits
validateattributes(E_kWh,{'numeric'},{'real','finite','scalar','nonnegative'});
validateattributes(Prequest_W,{'numeric'},{'real','finite','scalar'});
validateattributes(dt_h,{'numeric'},{'real','finite','scalar','positive'});
C = model.Capacity_kWh;
etaCh = model.EtaCharge;
etaDis = model.EtaDischarge;
validateattributes(C,{'numeric'},{'real','finite','scalar','nonnegative'});
validateattributes(etaCh,{'numeric'},{'real','finite','scalar','positive','<=',1});
validateattributes(etaDis,{'numeric'},{'real','finite','scalar','positive','<=',1});
validateattributes(model.ChargePowerMax_W,{'numeric'},{'real','finite','scalar','nonnegative'});
validateattributes(model.DischargePowerMax_W,{'numeric'},{'real','finite','scalar','nonnegative'});
validateattributes(model.SOCMin_pct,{'numeric'},{'real','finite','scalar','>=',0,'<=',100});
validateattributes(model.SOCMax_pct,{'numeric'},{'real','finite','scalar','>=',0,'<=',100});
assert(model.SOCMin_pct<=model.SOCMax_pct,'Invalid operational SoC limits.');
assert(E_kWh<=C+1e-10,'Initial energy exceeds physical capacity.');

%% 2. Limit requested terminal energy by power and available capacity
Emin = C*model.SOCMin_pct/100;
Emax = C*model.SOCMax_pct/100;
Echarge_kWh = 0;
Edischarge_kWh = 0;
if C>0 && Prequest_W>0
    room = max(Emax-E_kWh,0)/etaCh;
    Echarge_kWh = min([Prequest_W*dt_h/1000, ...
        model.ChargePowerMax_W*dt_h/1000, room]);
elseif C>0 && Prequest_W<0
    available = max(E_kWh-Emin,0)*etaDis;
    Edischarge_kWh = min([-Prequest_W*dt_h/1000, ...
        model.DischargePowerMax_W*dt_h/1000, available]);
end

%% 3. State update and explicit energy conservation
E_next_kWh = E_kWh + etaCh*Echarge_kWh - Edischarge_kWh/etaDis;
Pactual_W = 1000*(Echarge_kWh-Edischarge_kWh)/dt_h;
Eloss_kWh = (1-etaCh)*Echarge_kWh + (1/etaDis-1)*Edischarge_kWh;
residual = E_next_kWh-E_kWh-(Echarge_kWh-Edischarge_kWh-Eloss_kWh);
assert(abs(residual)<=1e-9*max(1,C),'Battery energy balance failed.');
assert(E_next_kWh>=-1e-10 && E_next_kWh<=C+1e-10,'Physical energy bounds violated.');

%% 4. Diagnostics
% Simulation calls that request only energy or power skip structure creation.
if nargout<4, return; end
soc = NaN; % SoC is undefined for the zero-capacity scenario.
if C>0, soc = 100*E_next_kWh/C; end
info = struct('SOC_pct',soc,'Charge_kWh',Echarge_kWh, ...
    'Discharge_kWh',Edischarge_kWh,'Loss_kWh',Eloss_kWh, ...
    'UnservedRequest_W',Prequest_W-Pactual_W, ...
    'EnergyBalanceResidual_kWh',residual, ...
    'PowerLimited',abs(Pactual_W-Prequest_W)>1e-7, ...
    'BelowReserve',E_next_kWh<Emin-1e-10, ...
    'AboveOperatingMaximum',E_next_kWh>Emax+1e-10);
end
