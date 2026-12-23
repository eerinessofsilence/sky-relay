import Speech

print("Один блок · \(Pilot.perSample) символов")
print("Три голоса Flash и один финалист Turbo · \(Pilot.total) символов · $\(Pilot.cost(Pilot.total))")
print("Предложенный потолок · \(Pilot.cap) символов · $\(Pilot.cost(Pilot.cap))")
print("Только расчёт по базовой ставке. Генераций нет.")
