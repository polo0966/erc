//
//  MainViewController.swift
//  ERC 에코러닝크루
//
//  Capacitor 7: 로컬 iOS 플러그인은 CAPBridgeViewController 서브클래스에서
//  bridge?.registerPluginInstance(...) 로 등록하고, Main.storyboard 의
//  Bridge View Controller customClass 를 MainViewController(customModule=App) 로 바꿔야 한다.
//

import UIKit
import Capacitor

class MainViewController: CAPBridgeViewController {
    override open func capacitorDidLoad() {
        super.capacitorDidLoad()
        bridge?.registerPluginInstance(ERCHealthKitPlugin())
    }
}
